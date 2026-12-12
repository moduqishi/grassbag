import 'dart:convert';

import 'mini_app_io.dart';
import 'mini_app_test_runner.dart';
import 'scripting_package_importer.dart';
import 'scripting_parser.dart';
import 'ui_protocol.dart';

/// Quick AI Studio action recipe backed by GrassBag's built-in Mini-App Architect Skill.
class GbMiniAppAiRecipe {
  const GbMiniAppAiRecipe({
    required this.id,
    required this.label,
    required this.shortLabel,
    required this.description,
    required this.instruction,
    required this.iconName,
  });

  final String id;
  final String label;
  final String shortLabel;
  final String description;
  final String instruction;
  final String iconName;
}

/// Per-file diff & AST pre-validation summary inside an AI-generated patch.
class GbMiniAppFileChange {
  const GbMiniAppFileChange({
    required this.path,
    required this.kind,
    this.oldPath,
    this.newContent,
    this.addedLines = 0,
    this.removedLines = 0,
    this.validationError,
  });

  /// `'add'` | `'modify'` | `'delete'` | `'rename'`
  final String kind;
  final String path;
  final String? oldPath;
  final String? newContent;
  final int addedLines;
  final int removedLines;
  final String? validationError;

  bool get isValid => validationError == null;
}

/// Structured multi-file patch extracted from ANY AI preset / LLM response.
class GbMiniAppAiPatch {
  const GbMiniAppAiPatch({
    required this.summary,
    required this.changes,
    required this.rawSourceFormat,
    this.entryFile,
    this.widgetFile,
    this.name,
    this.description,
    this.icon,
    this.accent,
  });

  final String summary;
  final List<GbMiniAppFileChange> changes;

  /// `'gb-miniapp-patch'` | `'multi-file-fenced'` | `'single-file-fallback'` | `'json-protocol'`
  final String rawSourceFormat;
  final String? entryFile;
  final String? widgetFile;
  final String? name;
  final String? description;
  final String? icon;
  final String? accent;

  bool get isEmpty => changes.isEmpty;
  bool get hasErrors => changes.any((c) => !c.isValid);
  List<String> get validationErrors => [
        for (final c in changes)
          if (c.validationError != null) '${c.path}: ${c.validationError}',
      ];

  /// Applies this patch onto a copy of [currentFiles] and returns the updated file map.
  Map<String, String> applyToFiles(Map<String, String> currentFiles) {
    final next = Map<String, String>.from(currentFiles);
    for (final change in changes) {
      switch (change.kind) {
        case 'delete':
          next.remove(change.path);
          break;
        case 'rename':
          final old = change.oldPath;
          if (old != null && next.containsKey(old)) {
            final existing = next.remove(old) ?? '';
            next[change.path] = change.newContent ?? existing;
          } else if (change.newContent != null) {
            next[change.path] = change.newContent!;
          }
          break;
        case 'add':
        case 'modify':
          if (change.newContent != null) {
            next[change.path] = change.newContent!;
          }
          break;
      }
    }
    return next;
  }

  /// Extracts a multi-file patch (or single-file update) from arbitrary AI markdown output.
  ///
  /// Supports:
  /// 1. Structured ```gb-miniapp-patch JSON block (preferred by the built-in Skill)
  /// 2. Multiple fenced code blocks annotated with `file="..."` / `path="..."` / `// file: ...` / `### path`
  /// 3. Single fenced TSX/TS/JS/JSON code block (smart fallback for any model or preset)
  static GbMiniAppAiPatch? parseFromResponse(
    String rawResponse, {
    required Map<String, String> currentFiles,
    required String activeFile,
    bool isScriptingProject = true,
  }) {
    final text = rawResponse.trim();
    if (text.isEmpty) return null;

    // 1. Structured `gb-miniapp-patch` JSON block (or plain ```json containing `"files": { ... }`)
    final patchBlockMatch = RegExp(
      r'```(?:gb-miniapp-patch|miniapp-patch|json)\s*\r?\n([\s\S]*?)```',
      caseSensitive: false,
    ).allMatches(text);

    for (final m in patchBlockMatch) {
      final candidate = (m.group(1) ?? '').trim();
      if (!candidate.startsWith('{')) continue;
      final parsed = _tryParseStructuredPatchJson(
        candidate,
        currentFiles: currentFiles,
        isScriptingProject: isScriptingProject,
      );
      if (parsed != null && !parsed.isEmpty) return parsed;
    }

    // 2. Multi-file fenced code blocks (`tsx file="components/Card.tsx"`, `// file: utils.ts`, `### index.tsx`)
    final multi = _tryParseMultiFileFencedBlocks(
      text,
      currentFiles: currentFiles,
      activeFile: activeFile,
      isScriptingProject: isScriptingProject,
    );
    if (multi != null && !multi.isEmpty) return multi;

    // 3. Single fenced code block fallback
    final singleBlock = RegExp(
      r'```(tsx|typescript|ts|jsx|javascript|js|json)?[^\n]*\r?\n([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(text);

    if (singleBlock != null) {
      final lang = (singleBlock.group(1) ?? '').toLowerCase();
      final body = (singleBlock.group(2) ?? '').trimRight();
      if (body.trim().isEmpty) return null;

      if (!isScriptingProject || lang == 'json') {
        final target = isScriptingProject
            ? (activeFile.toLowerCase().endsWith('.json') ? activeFile : 'script.json')
            : 'schema.json';
        final change = _buildFileChange(
          path: target,
          newContent: body,
          currentFiles: currentFiles,
          isScriptingProject: isScriptingProject,
        );
        return GbMiniAppAiPatch(
          summary: '已从 AI 回复提取 $target 更新',
          changes: [change],
          rawSourceFormat: isScriptingProject ? 'single-file-fallback' : 'json-protocol',
        );
      }

      // Check if body starts with `// file: xxx`
      final firstLinePath = _extractPathHintFromCodeHead(body);
      final target = _normalizeRelPath(firstLinePath ?? activeFile);
      final change = _buildFileChange(
        path: target,
        newContent: body,
        currentFiles: currentFiles,
        isScriptingProject: true,
      );
      return GbMiniAppAiPatch(
        summary: '已从 AI 回复提取 $target 代码更新',
        changes: [change],
        rawSourceFormat: 'single-file-fallback',
      );
    }

    // 4. Raw JSON fallback without code fences
    if (text.startsWith('{') && text.endsWith('}')) {
      final parsed = _tryParseStructuredPatchJson(
        text,
        currentFiles: currentFiles,
        isScriptingProject: isScriptingProject,
      );
      if (parsed != null && !parsed.isEmpty) return parsed;
    }

    return null;
  }

  static GbMiniAppAiPatch? _tryParseStructuredPatchJson(
    String rawJson, {
    required Map<String, String> currentFiles,
    required bool isScriptingProject,
  }) {
    dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    // Declarative GbUiProtocol JSON package?
    if (!isScriptingProject && decoded['pages'] is Map) {
      final pretty = const JsonEncoder.withIndent('  ').convert(decoded);
      return GbMiniAppAiPatch(
        summary: decoded['name']?.toString().trim().isNotEmpty == true
            ? '更新声明式小程序「${decoded['name']}」'
            : '更新声明式 JSON 配置',
        changes: [
          _buildFileChange(
            path: 'schema.json',
            newContent: pretty,
            currentFiles: currentFiles,
            isScriptingProject: false,
          ),
        ],
        rawSourceFormat: 'json-protocol',
        name: decoded['name']?.toString(),
        description: decoded['subtitle']?.toString() ?? decoded['description']?.toString(),
        icon: decoded['icon']?.toString(),
        accent: decoded['accent']?.toString(),
      );
    }

    final rawFiles = decoded['files'];
    final rawDeletes = decoded['deleteFiles'] ?? decoded['deletes'] ?? decoded['removeFiles'];
    final rawRenames = decoded['renameFiles'] ?? decoded['renames'];
    if (rawFiles is! Map && rawDeletes is! List && rawRenames is! Map) return null;

    final changes = <GbMiniAppFileChange>[];

    if (rawRenames is Map) {
      for (final e in rawRenames.entries) {
        final from = _normalizeRelPath(e.key.toString());
        final to = _normalizeRelPath(e.value.toString());
        if (from.isEmpty || to.isEmpty || from == to) continue;
        final carried = currentFiles[from];
        changes.add(
          GbMiniAppFileChange(
            kind: 'rename',
            oldPath: from,
            path: to,
            newContent: carried,
            validationError: carried != null ? _validateFileContent(to, carried, isScriptingProject) : null,
          ),
        );
      }
    }

    if (rawFiles is Map) {
      for (final e in rawFiles.entries) {
        final path = _normalizeRelPath(e.key.toString());
        if (path.isEmpty) continue;
        final content = e.value is String
            ? e.value as String
            : const JsonEncoder.withIndent('  ').convert(e.value);
        changes.add(
          _buildFileChange(
            path: path,
            newContent: content,
            currentFiles: currentFiles,
            isScriptingProject: isScriptingProject,
          ),
        );
      }
    }

    if (rawDeletes is List) {
      for (final item in rawDeletes) {
        final path = _normalizeRelPath(item?.toString() ?? '');
        if (path.isEmpty || !currentFiles.containsKey(path)) continue;
        final prevLines = _countLines(currentFiles[path] ?? '');
        changes.add(
          GbMiniAppFileChange(
            kind: 'delete',
            path: path,
            removedLines: prevLines,
          ),
        );
      }
    }

    if (changes.isEmpty) return null;

    return GbMiniAppAiPatch(
      summary: decoded['summary']?.toString().trim().isNotEmpty == true
          ? decoded['summary'].toString().trim()
          : 'AI 生成了 ${changes.length} 项文件变更',
      changes: changes,
      rawSourceFormat: 'gb-miniapp-patch',
      entryFile: decoded['entryFile']?.toString().trim(),
      widgetFile: decoded['widgetFile']?.toString().trim(),
      name: decoded['name']?.toString().trim(),
      description: decoded['description']?.toString().trim(),
      icon: decoded['icon']?.toString().trim(),
      accent: decoded['accent']?.toString().trim(),
    );
  }

  static GbMiniAppAiPatch? _tryParseMultiFileFencedBlocks(
    String markdown, {
    required Map<String, String> currentFiles,
    required String activeFile,
    required bool isScriptingProject,
  }) {
    final blockRe = RegExp(
      r'```([^\r\n`]*)\r?\n([\s\S]*?)```',
      multiLine: true,
    );
    final matches = blockRe.allMatches(markdown).toList(growable: false);
    if (matches.isEmpty) return null;

    final fileContents = <String, String>{};
    var explicitPathCount = 0;

    for (final m in matches) {
      final header = (m.group(1) ?? '').trim();
      final body = (m.group(2) ?? '').trimRight();
      if (body.trim().isEmpty) continue;

      // Skip gb-miniapp-patch (already attempted above)
      if (header.toLowerCase().startsWith('gb-miniapp-patch')) continue;

      String? path = _extractPathFromFenceHeader(header);
      path ??= _extractPathHintFromCodeHead(body);
      path ??= _extractPathFromPrecedingHeading(markdown, m.start);

      if (path != null) {
        final clean = _normalizeRelPath(path);
        if (clean.isNotEmpty) {
          explicitPathCount++;
          fileContents[clean] = body;
        }
      }
    }

    if (explicitPathCount == 0 || fileContents.isEmpty) return null;

    final changes = <GbMiniAppFileChange>[
      for (final e in fileContents.entries)
        _buildFileChange(
          path: e.key,
          newContent: e.value,
          currentFiles: currentFiles,
          isScriptingProject: isScriptingProject,
        ),
    ];

    return GbMiniAppAiPatch(
      summary: '从 AI 回复解析出 ${changes.length} 个文件更新',
      changes: changes,
      rawSourceFormat: 'multi-file-fenced',
    );
  }

  static String? _extractPathFromFenceHeader(String header) {
    final kv = RegExp(r'''(?:file|path|filename)\s*[:=]\s*["']?([^"'\s]+)["']?''', caseSensitive: false)
        .firstMatch(header);
    if (kv != null) return kv.group(1);

    // e.g. ```tsx components/StatCard.tsx
    final parts = header.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (parts.length >= 2) {
      final cand = parts[1].replaceAll(RegExp(r'''^["'`]|["'`]$'''), '');
      if (cand.contains('.') && !cand.contains('=')) return cand;
    }
    return null;
  }

  static String? _extractPathHintFromCodeHead(String body) {
    final firstLine = body.split('\n').first.trim();
    final m = RegExp(
      r'''^(?://|/\*)\s*(?:file|path|filename)\s*[:=]\s*([^\s*]+)\s*(?:\*/)?$''',
      caseSensitive: false,
    ).firstMatch(firstLine);
    return m?.group(1);
  }

  static String? _extractPathFromPrecedingHeading(String fullText, int fenceStart) {
    final prefix = fullText.substring((fenceStart - 220).clamp(0, fenceStart), fenceStart);
    final lines = prefix.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    if (lines.isEmpty) return null;
    final last = lines.last;
    final m = RegExp(
      r'''(?:^#{1,6}\s*|\*\*|`)([a-zA-Z0-9_./-]+\.(?:tsx|ts|jsx|js|json|css|md))(?:`|\*\*|:|\s|$)''',
      caseSensitive: false,
    ).firstMatch(last);
    return m?.group(1);
  }

  static GbMiniAppFileChange _buildFileChange({
    required String path,
    required String newContent,
    required Map<String, String> currentFiles,
    required bool isScriptingProject,
  }) {
    final prev = currentFiles[path];
    final isNew = prev == null;
    final diff = _computeLineDelta(prev ?? '', newContent);
    final err = _validateFileContent(path, newContent, isScriptingProject);
    return GbMiniAppFileChange(
      path: path,
      kind: isNew ? 'add' : 'modify',
      newContent: newContent,
      addedLines: diff.added,
      removedLines: diff.removed,
      validationError: err,
    );
  }

  static String? _validateFileContent(String path, String content, bool isScriptingProject) {
    final lower = path.toLowerCase();
    if (!isScriptingProject || lower == 'schema.json') {
      final res = GbMiniAppValidationResult.parseAndValidateJson(content);
      return res.ok ? null : (res.errors.firstOrNull ?? 'JSON Schema 校验失败');
    }
    if (lower.endsWith('.json')) {
      try {
        jsonDecode(content);
        return null;
      } catch (e) {
        return 'JSON 格式错误: $e';
      }
    }
    if (lower.endsWith('.tsx') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.jsx') ||
        lower.endsWith('.js')) {
      try {
        ScriptingParser.parse(content);
        return null;
      } on ScriptingSyntaxError catch (e) {
        return e.toString();
      } catch (e) {
        return e.toString();
      }
    }
    return null;
  }

  static ({int added, int removed}) _computeLineDelta(String oldText, String newText) {
    if (oldText.isEmpty) {
      return (added: _countLines(newText), removed: 0);
    }
    final oldLines = oldText.split('\n');
    final newLines = newText.split('\n');
    final oldCounts = <String, int>{};
    for (final l in oldLines) {
      oldCounts[l] = (oldCounts[l] ?? 0) + 1;
    }
    var common = 0;
    for (final l in newLines) {
      final c = oldCounts[l] ?? 0;
      if (c > 0) {
        oldCounts[l] = c - 1;
        common++;
      }
    }
    return (
      added: (newLines.length - common).clamp(0, 99999),
      removed: (oldLines.length - common).clamp(0, 99999),
    );
  }

  static int _countLines(String s) => s.isEmpty ? 0 : s.split('\n').length;

  static String _normalizeRelPath(String raw) {
    var p = raw.replaceAll('\\', '/').trim();
    p = p.replaceFirst(RegExp(r'^\./+'), '');
    p = p.replaceFirst(RegExp(r'^/+'), '');
    if (p.contains('..')) return '';
    return p;
  }
}

/// Built-in GrassBag Mini-App & iOS Scripting Architect Skill (`grassbag-miniapp-builder`).
///
/// Works seamlessly with ANY GrassBag Agent Preset (standard, 小码酱, custom user presets,
/// imported DSH presets, or external LLMs) — both via in-IDE AI Copilot and native DSH `/skill:`.
class GbMiniAppAiSkill {
  const GbMiniAppAiSkill._();

  static const String skillName = 'grassbag-miniapp-builder';
  static const String skillTitle = 'GrassBag 小程序架构师 Skill';
  static const String skillVersion = '3.0.0';

  /// Curated quick recipes shown inside the Studio IDE AI Copilot panel.
  static const List<GbMiniAppAiRecipe> recipes = <GbMiniAppAiRecipe>[
    GbMiniAppAiRecipe(
      id: 'build_from_scratch',
      label: '从零生成完整小程序',
      shortLabel: '全新生成',
      description: '按需求设计完整多文件工程（script.json + index.tsx + skills.ts + components/）',
      instruction:
          '请从零设计并实现一个生产级、交互完整、手机端触控友好的 GrassBag Scripting TSX 多文件小程序（包含 script.json、index.tsx、可选 skills.ts 技能模块及合理拆分的 components/、utils/ 模块）。',
      iconName: 'sparkles',
    ),
    GbMiniAppAiRecipe(
      id: 'register_ai_skill',
      label: '注册为 AI 技能 (Skill)',
      shortLabel: '注册技能',
      description: '在 script.json + skills.ts 注册结构化 AI Skill，让主对话 AI 直接调用本小程序完成任务',
      instruction:
          '请为当前小程序设计并注册 1~3 个高价值 AI 技能（Skill）：1）在 script.json 的 "skills" 数组声明 id、name、description、entry("skills.ts")、handler、mode("headless" 或 "foreground")、parameters 和 examples；2）新建或更新 skills.ts 导出对应的 async 处理函数，直接读写与主界面一致的 Storage 数据并返回 { ok, summary, ... }，确保主对话 AI 可直接调用并实时同步数据到界面。',
      iconName: 'bolt',
    ),
    GbMiniAppAiRecipe(
      id: 'add_embedded_ai',
      label: '接入内置 AI 能力 (GrassBag.ai)',
      shortLabel: '接入 AI',
      description: '使用 GrassBag.ai.ask / askJson / stream 在小程序内部直接调用大模型智能分析与生成',
      instruction:
          '请为当前小程序深度接入 GrassBag.ai.ask / GrassBag.ai.askJson / GrassBag.ai.stream（独立无痕会话，不污染主聊天记录），增加智能分析、自动提取结构化数据或一键生成内容等 AI 能力，并做好加载态、流式展示与离线降级提示。',
      iconName: 'brain',
    ),
    GbMiniAppAiRecipe(
      id: 'mobile_ux_tune',
      label: '手机端小屏视觉与触控调优',
      shortLabel: '手机调优',
      description: '优化窄屏排版、触控热区、Liquid Glass 卡片层级、暗黑/浅色对比度与零溢出',
      instruction:
          '请针对手机窄屏（360~430pt）全面调优当前小程序的布局与交互体验：确保所有横向行均不会溢出挤压，按钮触控高度舒适，顶部信息层级清晰（HeroCard / MetricGrid / Section / Badge），兼顾暗黑与浅色模式可读性，并加入恰当的 HapticFeedback 反馈。',
      iconName: 'paintbrush',
    ),
    GbMiniAppAiRecipe(
      id: 'modify_feature',
      label: '按需求新增或改动功能',
      shortLabel: '新增/修改',
      description: '保留现有工程结构与数据模型，精准增量改造或新增页面与能力',
      instruction:
          '请在充分理解当前工程全部文件的前提下，按我的需求对现有小程序进行精准增量改造，尽量复用已有状态与组件，并输出完整可运行的相关文件。',
      iconName: 'wand',
    ),
    GbMiniAppAiRecipe(
      id: 'fix_diagnostics',
      label: '一键修复语法与测试报错',
      shortLabel: '修复报错',
      description: '分析 AST 诊断、自动化测试报告与控制台日志，彻底修复编译与运行时异常',
      instruction:
          '请根据当前工程的语法诊断错误、自动化测试报告与控制台日志，定位根本原因并一次性修复所有语法、类型、导入路径、渲染空白、Skill 导出缺失或运行时异常，确保全套自测 100% 通过。',
      iconName: 'wrench',
    ),
    GbMiniAppAiRecipe(
      id: 'auto_test_harden',
      label: '编写自检测试并加固边界',
      shortLabel: '自测加固',
      description: '新增 export async function runTests() 自动化冒烟测试，并修复空状态/异常处理',
      instruction:
          '请为当前小程序补齐空状态与异常边界处理，并在 tests/smoke.test.ts 或入口模块导出 `export async function runTests()` 验证核心计算逻辑、Storage 读写与已注册 Skill 处理函数，返回 `{ ok: true, summary: "..." }`。',
      iconName: 'checkmark_shield',
    ),
    GbMiniAppAiRecipe(
      id: 'add_widget',
      label: '生成桌面小组件 (widget.tsx)',
      shortLabel: '添加小组件',
      description: '为当前小程序新增 widget.tsx（Widget.present）并共享核心数据模型',
      instruction:
          '请为当前小程序新增或完善桌面小组件入口文件 widget.tsx（使用 Widget.present(<.../>)），并与主应用共享 Storage 持久化数据与主题配色。',
      iconName: 'square_grid',
    ),
    GbMiniAppAiRecipe(
      id: 'modular_refactor',
      label: '多文件组件化架构重构',
      shortLabel: '组件重构',
      description: '将单文件脚本清晰拆分为 components/、utils/、skills.ts 与 index.tsx',
      instruction:
          '请将当前代码重构为清晰的多文件模块化工程（例如 types.ts、utils/storage.ts、skills.ts、components/*.tsx、index.tsx），消除重复逻辑并保持全部功能与界面一致。',
      iconName: 'folder',
    ),
    GbMiniAppAiRecipe(
      id: 'add_api_network',
      label: '接入网络 API / WebSocket / 数据库',
      shortLabel: '接入 API',
      description: '使用 fetch / WebSocket / Database / Storage 接入真实数据与本地缓存',
      instruction:
          '请为当前小程序接入完整的数据层能力（如 fetch 请求、WebSocket 实时推送或 Database/Storage 持久化缓存），包含加载态、错误提示与下拉/按钮刷新。',
      iconName: 'globe',
    ),
  ];

  /// Complete DSH-compatible `SKILL.md` with YAML frontmatter (shipped both inside GrassBag
  /// and automatically seeded into `~/.dsh/skills/grassbag-miniapp-builder/SKILL.md`).
  static const String skillMarkdown = r'''---
name: grassbag-miniapp-builder
description: 构建、修改、重构与调试 GrassBag 原生小程序（完全兼容 iOS Scripting TSX/TS/ES2023+ 语法与 GrassBag Liquid Glass 扩展组件及全权限 SDK）。适用于任意 Agent 预设。
whenToUse: 当用户要求新建、修改、美化、调试、拆分或为 GrassBag / Scripting 编写原生小程序（.tsx / .ts / script.json / widget.tsx / 声明式 JSON）时激活此 Skill。
metadata:
  platform: cross-platform
  runtime: grassbag-scripting-v2
  version: 2.0.0
---

# GrassBag 原生小程序架构师 Skill (`grassbag-miniapp-builder`)

你正在协助用户在 **GrassBag 原生小程序引擎（完全兼容 iOS Scripting TSX + GrassBag 扩展能力）** 中构建或修改小程序。无论当前使用什么 Agent 预设或模型，都必须严格遵循以下运行规范与多文件输出协议。

## 1. 工程结构规范

一个标准的 GrassBag Scripting 小程序工程包含：
- `script.json`：清单文件（`name`、`description`、`icon`、`color`、`version`、`author`、`localizedNames`）
- `index.tsx`：主入口文件（调用 `Navigation.present(<App />)` 或 `export default function App()`）
- `widget.tsx`（可选）：桌面小组件入口（调用 `Widget.present(<WidgetView />)`）
- `components/*.tsx` / `utils/*.ts` / `types.ts`（可选）：多文件相对路径模块（支持 `import { ... } from "./components/Card"`、`export * from "./utils"`）

## 2. 完整支持的 TS / TSX / ES2023+ 语法与 React Hooks

- **语法**：支持 TypeScript 泛型/接口/`type`/函数重载/参数属性/`as`/`satisfies`/非空断言 `!`/可选链 `?.`/空值合并 `??`、`class`/`extends`/`super`/`get`/`set`/私有字段 `#x`、`async`/`await`、`for await`、解构赋值、正则、模板字符串与 `String.raw`、JSX 片段 `<>...</>`、泛型 JSX `<Picker<string> />`。
- **内置 Hooks & 动画**（从 `"scripting"` 导入，亦可直接全局使用）：
  `useState`, `useEffect`, `useLayoutEffect`, `useMemo`, `useCallback`, `useRef`, `useReducer`, `useObservable`（支持惰性初始化、`.value`/`.setValue`/`.subscribe`/`.unsubscribe`/`.dispose`）, `Observable`, `createContext`, `useContext`, `useColorScheme`, `useDismiss`, `useWindowDimensions`, `useNavigation`, `useKeyboardVisible`, `useId`, `useTransition`, `useDeferredValue`, `memo`, `forwardRef`, `modifiers()`（官方链式修饰器构建器）, `withAnimation`, `Animation`, `Transition`。
- **注意**：
  - 入口文件请使用 `Navigation.present(<App />)` 或 `export default function App()`（不要只定义组件而不呈现/导出）。
  - 不要依赖浏览器 DOM（如 `document.getElementById`、`div`/`span`）或未安装的 npm 第三方包；所有 UI 均使用下方原生组件。

## 3. 内置原生 UI 组件库（跨 macOS / iOS / Android / Web 一致渲染）

### iOS Scripting / SwiftUI 标准组件（严格对齐 `scriptingapp.github.io/zh/`）
- **导航与容器**：`NavigationStack`, `NavigationSplitView`, `NavigationView`, `NavigationLink`, `Toolbar`, `ToolbarItem`, `ToolbarItemGroup`, `ToolbarSpacer`, `VStack`, `HStack`, `ZStack`, `LazyVStack`, `LazyHStack`, `LazyVGrid`, `LazyHGrid`, `FlowLayout`, `Grid`, `GridRow`, `ScrollView`, `ScrollViewReader`, `List`, `Form`, `Section`, `Group`, `GroupBox`, `ControlGroup`, `DisclosureGroup`, `LabeledContent`, `TabView`（支持 `selection={useObservable(0)}`）, `Tab`, `GeometryReader`, `EnvironmentValuesReader`, `NamespaceReader`, `GlassEffectContainer`, `Spacer`, `Divider`, `ForEach`（支持 `data={obs} builder={(item, i) => ...}` 与旧版 `count+itemBuilder`）, `ReorderableForEach`, `EmptyView`
- **文本、时间与媒体**：`Text`, `TimerText`, `DateLabel`, `DateRangeLabel`, `DateIntervalLabel`, `TimerIntervalLabel`, `Label`, `Image` (`systemName` / `imageUrl` / `filePath`), `AsyncImage`, `SVG` (`code` / `url` / `filePath`), `QRImage`, `Markdown`, `WebView`, `VideoPlaybackView`/`AVPlayerView`/`VideoPlayer`, `Editor` (`controller={new EditorController()}`), `DirectoryBrowserView`, `Map`/`Marker`/`Annotation`, `Color`, `LinearGradient`, `RadialGradient`, `AngularGradient`, `Rectangle`, `RoundedRectangle`, `UnevenRoundedRectangle`, `ConcentricRectangle`, `Circle`, `Capsule`, `Ellipse`, `PathShape` (`path={new Path2D()}`)
- **交互控件**：`Button` (`title` / `systemImage` / `role` / `action`), `EditButton`, `Link`, `ShareLink`, `Toggle` (`title` / `value` / `onChanged`), `TextField`, `SecureField`, `TextEditor`, `Slider`, `Stepper`, `Picker`, `SegmentedControl`, `DatePicker`, `ColorPicker`, `Menu`（支持 JSX `label`）, `ProgressView`, `Gauge`, `RatingStars`, `ContentUnavailableView`
- **数据可视化与表格**：`Chart`, `BarChart`, `BarStackChart`, `Bar1DChart`, `BarGanttChart`, `LineChart`, `LineCategoryChart`, `LinePlot`, `AreaChart`, `AreaStackChart`, `AreaPlot`, `RangeAreaChart`, `PieChart`, `DonutChart`, `PointChart`, `RuleChart`, `HeatMapChart`（搭配 `BarMark`, `LineMark`, `AreaMark`, `SectorMark`, `PointMark`, `RuleMark`）, `Canvas`, `TimelineCanvas`, `Table`
- **小组件与灵动岛**：`LiveActivityUI`, `LiveActivityUIExpandedLeading/Trailing/Center/Bottom`, `LiveActivityUICompactLeading/Trailing`, `LiveActivityUIMinimal`, `WidgetPreview`, `AccessoryWidgetBackground`

### GrassBag 旗舰扩展组件（强烈推荐用于提升精致度）
- `HeroCard` (`title`, `subtitle`, `badge`, `icon`, `accent`)
- `MetricCard` (`label`, `value`, `delta`, `trend`, `icon`) & `MetricGrid` (`columns`)
- `Badge` (`label`, `tone`: `"accent" | "ok" | "warn" | "error" | "neutral"`)
- `AlertBanner` (`title`, `message`, `tone`)
- `Sparkline` (`values`, `height`, `color`)
- `Timeline` (`items`: `[{ title, subtitle, time, tone }]`)
- `Avatar` (`name`, `size`), `QrCode` (`data`, `size`), `CodeBlock` (`code`, `language`), `Mermaid` (`code`), `SvgView` (`svg`), `TtsBar` (`text`), `SearchBar` (`value`, `placeholder`, `onChanged`), `Chips` (`options`, `selected`, `onSelected`), `KvList` (`items`: `[{ key, value }]`), `Card`

### 常用通用修饰属性 (Modifiers)
`modifiers={modifiers().padding(12).background("blue").cornerRadius(10)}`（官方链式修饰器按严格顺序叠加）、`padding`, `frame` (`{ width, height, maxWidth, alignment }`), `background`, `foregroundStyle`, `font`, `cornerRadius`, `opacity`, `clipShape`, `shadow`, `border`, `glassEffect`, `onTapGesture`, `navigationTitle`, `toolbar` (`{ topBarLeading, topBarTrailing, principal, bottomBar, primaryAction }`), `sheet`, `fullScreenCover`, `alert`, `confirmationDialog`, `toast`（支持 boolean 与 `Observable<boolean>`）, `contextMenu`, `swipeActions`, `searchable`。

## 4. 内置系统与 GrassBag 扩展 API

- **存储与文件**：`Storage` (`get/set/setData/getData/remove/contains/keys/clear`，全面支持 `{ shared: true }` 跨脚本共享域), `CloudSharedData`, `FileManager` (`documentsDirectory`, `readAsString/writeAsString/exists/remove/bookmarkedPath` + Sync 版本), `Path.join`, `Database`/`SQLite`, `Keychain`, `Archive`/`Zip` (`openForMode/createZip/extractZip`)
- **网络、定时器与 Node 兼容**：`fetch(url, init)`（`Headers`/`FormData`/`Blob`/`Request`/`Response`/`AbortController`/`AbortSignal`）、`new WebSocket(url)`、`WebScraper` (`fetchHtml/scrape`)、`DownloadManager`、全局定时器（支持变长参数）+ `node:timers` / `node:timers/promises` / `node:events` / `node:path` / `node:buffer` / `node:process`
- **交互、本地化与设备**：`Dialog` (`alert({ message, buttonLabel })`, `confirm`, `prompt({ obscureText })`, `actionSheet` 返回索引或 `null`), `HapticFeedback`, `Pasteboard`, `Notification`, `Device`, `L10n` (`locale/t/register/localize`), `DateFormatter`, `DateComponents`, `QRCode` (`generate/parse/scan`), `LocalAuth` (`authenticate`), `Location`, `AudioPlayer`, `SharedAudioSession`, `VideoPlaybackController`, `Speech`, `Safari`, `ShareSheet`, `Photos`, `Camera`, `DocumentPicker`, `QuickLook`, `EditorController`, `Path2D`, `DragGesture`
- **日历与日程**：`Calendar`, `Reminder`, `Contacts`
- **加密与编码**：`Crypto`, `new JWT({ algorithm, secret })` (`sign/verify/decode`), `UUID` (`UUID.string()`), `Data` (`fromRawString/fromBase64String/fromHexString/slice`), `TextEncoder`/`TextDecoder`, `URL`/`URLSearchParams`, `Intl.NumberFormat`/`Intl.DateTimeFormat`
- **脚本生命周期与 GrassBag 专属 AI 超能力**：
  - `Script` (`name/id/directory/env`, `invocation/metadata/queryParameters/onResume/onError/present/exit/createRunURLScheme`), `ScriptSession`, `Intent`, `Navigation`, `Widget`, `LiveActivity`
  - **嵌入式直连 AI（独立无痕会话，不污染主聊天）**：
    - `await GrassBag.ai.ask(prompt, { system?, presetId?, model? })` → 返回纯文本结果
    - `await GrassBag.ai.askJson(prompt, { schema?, system? })` → 自动解析返回结构化 JSON 对象
    - `await GrassBag.ai.stream(prompt, (delta, full) => ..., { system? })` → 实时流式回调更新界面状态
    - `await GrassBag.ai.summarize(text, { style? })` / `await GrassBag.ai.sendToChat(prompt)`
    - `Assistant.requestStructuredData(prompt, opts)` / `Assistant.requestStreaming(prompt, onChunk)`（兼容官方 Scripting AI 接口）
  - **小程序注册为 AI Skill（让 GrassBag 主对话 AI 直接调用本小程序扩展能力！）**：
    1. 在 `script.json` 声明 `"skills"` 数组：
       ```json
       "skills": [
         {
           "id": "add_item",
           "name": "新增记录",
           "description": "向本小程序添加一条记录并持久化到 Storage",
           "entry": "skills.ts",
           "handler": "addItem",
           "mode": "headless",
           "parameters": {
             "title": { "type": "string", "description": "内容", "required": true }
           },
           "examples": ["帮我添加一条待办"]
         }
       ]
       ```
    2. 在 `skills.ts` 导出 `export async function addItem(args) { ... Storage.set(...); return { ok: true, summary: "..." }; }`（亦可调用 `GrassBag.skills.register({ id, name, description, handler })` 动态注册，或用 `GrassBag.skills.invoke(appId, skillId, args)` 跨小程序组合调用！）。
  - **自动化自检测试约定**：可在 `tests/smoke.test.ts` 或入口文件导出 `export async function runTests()`，返回 `{ ok: true, summary: "..." }`，GrassBag IDE 与 AI 自动闭环会自动运行它验证正确性。
  - `GrassBag.workspace`, `GrassBag.host`, `GrassBag.phone`, `GrassBag.cron`, `GrassBag.permissions`

## 5. 必须遵守的输出协议（IDE 一键应用）

每次构建或修改小程序时，请先用 1~3 句简短说明本次改动亮点，然后**务必输出一个完整的 `gb-miniapp-patch` JSON 代码块**，列出所有新增或修改的文件的**完整源码**（禁止使用 `// ... 省略` 占位符！）：

```gb-miniapp-patch
{
  "summary": "简述本次构建或修改内容",
  "name": "小程序名称（可选）",
  "description": "一句话简介（可选）",
  "icon": "sparkles",
  "accent": "teal",
  "entryFile": "index.tsx",
  "files": {
    "script.json": "{\n  \"name\": \"...\",\n  \"description\": \"...\",\n  \"icon\": \"sparkles\",\n  \"color\": \"teal\"\n}",
    "index.tsx": "完整 TSX 代码..."
  },
  "deleteFiles": [],
  "renameFiles": {}
}
```

### 质量红线
1. 所有 `.tsx` / `.ts` 文件必须语法完整、括号与 JSX 标签严格闭合，禁止截断或省略代码。
2. 优先把复杂页面拆分为清晰的 `components/*.tsx` 与 `utils/*.ts`，保持可读性与可维护性。
3. 列表、按钮、卡片等交互均需配合 `HapticFeedback` 或状态反馈，确保在桌面宽屏与手机窄屏都不挤压溢出。
''';

  /// Compact summary of the Skill for token-efficient injection into IDE Copilot turns.
  static const String compactSkillDirectives = r'''
[Built-in Skill: grassbag-miniapp-builder v3.0.0]
你正在 GrassBag 原生小程序 Studio IDE 中协助用户构建、自动测试、调优并注册 AI 技能（兼容 iOS Scripting TSX + GrassBag UI/AI SDK，运行于 Android/iOS/macOS/Web）。

核心能力速查：
- 语法：完整 TS/TSX/ES2023+、相对路径多文件 import、React Hooks (useState/useEffect/useMemo/useCallback/useRef/useReducer/useObservable/useContext/useColorScheme/useDismiss/useWindowDimensions/useId/memo/forwardRef)。
- 入口：主入口 `index.tsx`（调用 `Navigation.present(<App />)` 或 `export default function App()`），可选桌面小组件 `widget.tsx`，可选技能处理器 `skills.ts`，可选自测 `tests/smoke.test.ts`（`export async function runTests()`），配置 `script.json`。
- 标准组件：NavigationStack, NavigationLink, VStack, HStack, ZStack, LazyVGrid, Grid, GridRow, ScrollView, List, Form, Section, Group, GroupBox, DisclosureGroup, LabeledContent, TabView, Tab, GeometryReader, GlassEffectContainer, Text, TimerText, Label, Image, AsyncImage, Markdown, WebView, Button, Link, ShareLink, Toggle, TextField, SecureField, TextEditor, Slider, Stepper, Picker, SegmentedControl, DatePicker, ColorPicker, Menu, ProgressView, Gauge, RatingStars, ContentUnavailableView, Spacer, Divider, Chart/BarChart/LineChart/AreaChart/PieChart/DonutChart/PointChart (+ *Mark), Canvas, Table, LiveActivityUI*。
- GrassBag 旗舰组件：HeroCard, MetricCard, MetricGrid, Badge, AlertBanner, Sparkline, Timeline, Avatar, QrCode, CodeBlock, Mermaid, SvgView, TtsBar, SearchBar, Chips, KvList, Card。
- 系统与 AI 扩展 API：Storage, FileManager, Path, fetch, WebSocket, Dialog, HapticFeedback, Pasteboard, Notification, Device, Location, AudioPlayer, Speech, Safari, ShareSheet, Photos, Camera, DocumentPicker, Keychain, Crypto, Data, Calendar, Reminder, Contacts, Database, Zip, QuickLook, LiveActivity, Widget, Script, Navigation, Assistant, GrassBag.ai (`ask`/`askJson`/`stream`/`summarize`/`sendToChat`), GrassBag.skills (`register`/`list`/`invoke`), GrassBag.workspace/host/phone/cron。
- 小程序注册 AI 技能：在 `script.json` 添加 `"skills": [{ "id", "name", "description", "entry": "skills.ts", "handler", "mode": "headless"|"foreground", "parameters": { ... }, "examples": [...] }]` 并在 `skills.ts` 导出对应 async 函数返回 `{ ok: true, summary: "...", ... }`，主对话 AI 即可自动发现并调用该小程序！

严格输出要求（确保 IDE 可一键校验、自动运行自测并应用）：
1. 禁止使用 `div/span/document/window.alert` 等浏览器 DOM，禁止省略代码（不要写 `// ... 其余不变`）。
2. 先简短说明方案，再输出一个标准 ```gb-miniapp-patch``` JSON 代码块，包含 `summary` 和所有新增/修改文件的完整源码：
```gb-miniapp-patch
{
  "summary": "本次改动简述",
  "entryFile": "index.tsx",
  "files": {
    "script.json": "{ ... }",
    "index.tsx": "完整代码..."
  },
  "deleteFiles": [],
  "renameFiles": {}
}
```
''';

  /// Builds a rich, preset-agnostic prompt injecting the built-in Skill + full project context
  /// so ANY preset (`standard`, 小码酱, custom user presets, external models) produces valid
  /// multi-file mini-app patches.
  static String buildIdePrompt({
    required String userInstruction,
    required GbMiniAppPackage package,
    required Map<String, String> projectFiles,
    required String activeFile,
    GbMiniAppAiRecipe? recipe,
    List<String> diagnostics = const [],
    List<String> recentConsoleErrors = const [],
    GbMiniAppTestReport? testReport,
    bool includeAllFiles = true,
    bool includeFullSkill = false,
    String? presetName,
  }) {
    final sb = StringBuffer();
    sb.writeln(includeFullSkill ? skillMarkdown.trim() : compactSkillDirectives.trim());
    sb.writeln();

    if (presetName != null && presetName.trim().isNotEmpty) {
      sb.writeln('当前运行预设：$presetName（请严格遵循上述 grassbag-miniapp-builder Skill 规范与 gb-miniapp-patch 输出协议）。');
    }

    sb.writeln('## 当前小程序工程上下文');
    sb.writeln('- 名称：${package.name}');
    sb.writeln('- ID：${package.id}');
    sb.writeln('- 模式：${package.isScripting ? "Scripting TSX 多文件工程" : "GbUiProtocol v$kGbUiProtocolVersion 声明式 JSON"}');
    sb.writeln('- 入口文件：${package.entryFile}${package.widgetFile != null ? " · 小组件入口：${package.widgetFile}" : ""}');
    sb.writeln('- 当前正在编辑的文件：$activeFile');

    final sortedPaths = projectFiles.keys.toList()..sort();
    sb.writeln('- 工程文件树（${sortedPaths.length} 个文件）：${sortedPaths.join(", ")}');

    if (diagnostics.isNotEmpty) {
      sb.writeln();
      sb.writeln('## 当前语法/校验诊断错误（请务必一并修复）');
      for (final d in diagnostics.take(16)) {
        sb.writeln('- $d');
      }
    }

    if (recentConsoleErrors.isNotEmpty) {
      sb.writeln();
      sb.writeln('## 最近运行时控制台报错');
      for (final e in recentConsoleErrors.take(10)) {
        sb.writeln('- $e');
      }
    }

    if (testReport != null) {
      sb.writeln();
      sb.writeln('## 最新自动化测试与渲染树诊断');
      sb.writeln(testReport.toAiFeedbackMarkdown());
    }

    // Attach source files within a safe token budget (~28,000 chars total)
    const maxTotalChars = 28000;
    var usedChars = 0;

    void appendFile(String path, String content) {
      if (content.startsWith('data:') && content.length > 256) {
        sb.writeln();
        sb.writeln('### 文件: `$path` (二进制资源，长度 ${content.length} 字符，保持原样即可)');
        return;
      }
      final remaining = maxTotalChars - usedChars;
      if (remaining <= 200) return;
      final body = content.length > remaining
          ? '${content.substring(0, remaining)}\n/* ... 已截断其余 ${content.length - remaining} 字符 ... */'
          : content;
      usedChars += body.length;
      final ext = path.contains('.') ? path.split('.').last.toLowerCase() : 'tsx';
      sb.writeln();
      sb.writeln('### 文件: `$path`');
      sb.writeln('```$ext');
      sb.writeln(body);
      sb.writeln('```');
    }

    sb.writeln();
    sb.writeln('## 当前工程源码');
    if (projectFiles.containsKey(activeFile)) {
      appendFile(activeFile, projectFiles[activeFile]!);
    }
    if (includeAllFiles) {
      for (final p in sortedPaths) {
        if (p == activeFile) continue;
        appendFile(p, projectFiles[p] ?? '');
      }
    } else if (projectFiles.containsKey('script.json') && activeFile != 'script.json') {
      appendFile('script.json', projectFiles['script.json']!);
    }

    sb.writeln();
    sb.writeln('## 用户本次需求');
    if (recipe != null) {
      sb.writeln('【内置任务模式：${recipe.label}】');
      sb.writeln(recipe.instruction);
      sb.writeln();
    }
    final cleanReq = userInstruction.trim();
    sb.writeln(
      cleanReq.isNotEmpty
          ? cleanReq
          : (recipe != null ? '请直接按上述任务模式执行并输出完整 gb-miniapp-patch。' : '请优化当前小程序并输出完整 gb-miniapp-patch。'),
    );

    if (!package.isScripting) {
      sb.writeln();
      sb.writeln('注意：当前项目为声明式 JSON 模式，请直接输出完整合法的 GbUiProtocol v$kGbUiProtocolVersion JSON 代码块。');
    }

    return sb.toString();
  }

  /// Builds a concise, tool-first prompt tailored for GrassBag's Main AI Chat
  /// (which natively exposes `miniapp_inspect`, `miniapp_build`, `miniapp_test`,
  /// `miniapp_open`, and `miniapp_call_skill` via `dsh-gbridge`).
  static String buildMainChatPrompt({
    required String userInstruction,
    GbMiniAppPackage? package,
    String? activeFile,
    List<String> diagnostics = const [],
    List<String> consoleErrors = const [],
    GbMiniAppTestReport? testReport,
    bool preferScripting = true,
    bool includeAiSkill = false,
    bool isNewApp = false,
    String acceptance = '',
  }) {
    final sb = StringBuffer();
    final cleanReq = userInstruction.trim();

    if (isNewApp || package == null) {
      final modeLabel = preferScripting
          ? 'Scripting TSX 原生小程序'
          : 'GbUiProtocol v$kGbUiProtocolVersion 声明式 JSON 小程序';
      sb.writeln('请帮我构建一个 $modeLabel：');
      sb.writeln(cleanReq.isNotEmpty ? cleanReq : '请设计并实现一个精致实用的原生小程序');
      sb.writeln();
      sb.writeln('先用三句话列出首屏、核心操作、数据与权限，再做一个可离线试用的版本。');
      sb.writeln(
          '验收：${acceptance.trim().isEmpty ? '空状态有下一步，完成一次核心操作，退出再打开仍符合预期。' : acceptance.trim()}');
      sb.writeln('不要加入未要求的网络请求、系统权限或真实个人数据。');
      sb.writeln('要求：');
      if (preferScripting) {
        sb.writeln(
          '- 调用 `miniapp_build` 创建，包含可执行的 `runTests()` 验证核心行为。读取 testReport，按文件行号修复；最多两轮，不得以删除测试或降级功能求通过。',
        );
        if (includeAiSkill) {
          sb.writeln(
            '- 请同时在 `script.json` 的 `"skills"` 中注册 1~2 个高实用价值的 AI 技能（并在 `skills.ts` 导出对应的 async 处理函数读写同一份 `Storage` 数据），并导出 `runTests()` 自测函数。',
          );
        }
        if (!includeAiSkill) sb.writeln('- 不要创建或注册 AI 技能。');
        sb.writeln('- 仅在我确认且 saved=true 后说明如何预览和还原。若 retryable=false、取消或超时，停止操作。不要自动运行或发布。');
      } else {
        sb.writeln(
          '- 仅输出合法的 GbUiProtocol v$kGbUiProtocolVersion 声明式 JSON 配置，供我在工坊检查和导入。不要用 TSX 工具保存。',
        );
      }
      return sb.toString().trim();
    }

    sb.writeln(
      '请帮我协作修改小程序「${package.name}」（`appId: ${package.id}`'
      '${activeFile != null && activeFile.isNotEmpty ? "，当前查看文件：`$activeFile`" : ""}）：',
    );
    if (cleanReq.isNotEmpty) {
      sb.writeln(cleanReq);
    }

    if (diagnostics.isNotEmpty) {
      sb.writeln();
      sb.writeln('当前语法/校验报错：');
      for (final d in diagnostics.take(8)) {
        sb.writeln('- $d');
      }
    }

    if (consoleErrors.isNotEmpty) {
      sb.writeln();
      sb.writeln('最近运行日志异常：');
      for (final e in consoleErrors.take(6)) {
        sb.writeln('- $e');
      }
    }

    if (testReport != null && !testReport.passed) {
      sb.writeln();
      sb.writeln('最近自测报告（${testReport.score}/100 分，${testReport.failCount} 项未通过）：');
      for (final c in testReport.checks.where((x) => !x.isPass).take(6)) {
        sb.writeln('- ${c.title}：${c.detail}');
      }
    }

    sb.writeln();
    sb.writeln(
      '请先调用 `miniapp_inspect({ appId: "${package.id}" })` 读取保存版本，把 app.revision 作为 baseRevision 传给 `miniapp_build`，保留无关文件和现有权限，补齐回归测试。只在 retryable=true 时按文件行号修复，最多两轮；如拒绝、超时或冲突请停止。只有 saved=true 才算完成，不要自动运行。',
    );
    return sb.toString().trim();
  }

  /// Installs the built-in Skill into local `~/.dsh/skills/grassbag-miniapp-builder/SKILL.md`
  /// on desktop hosts so every DSH preset (CLI / Desktop / GrassBag) can invoke `/skill:grassbag-miniapp-builder`.
  static Future<({bool ok, String path, String? error})> installToLocalDsh() {
    return miniAppInstallLocalDshSkill(
      skillName: skillName,
      markdown: skillMarkdown,
    );
  }

  /// Builds a clean standalone starter `script.json` for a new Mini-App file set.
  static String buildDefaultScriptJson(GbMiniAppPackage pkg) {
    return const JsonEncoder.withIndent('  ').convert(
      ScriptingPackageImporter.buildScriptJson(pkg),
    );
  }
}
