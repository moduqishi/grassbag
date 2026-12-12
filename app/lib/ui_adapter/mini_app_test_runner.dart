import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../state/app_state.dart';
import 'mini_app_capabilities.dart';
import 'mini_app_registry.dart';
import 'mini_app_skill_registry.dart';
import 'scripting_package_importer.dart';
import 'scripting_parser.dart';
import 'scripting_runtime.dart';
import 'ui_protocol.dart';

/// Single automated test check item produced by [GbMiniAppTestRunner].
@immutable
class GbMiniAppTestCheck {
  const GbMiniAppTestCheck({
    required this.id,
    required this.stage,
    required this.title,
    required this.status,
    required this.detail,
    this.file,
    this.line,
  });

  final String id;

  /// `'syntax'` | `'runtime'` | `'ui'` | `'skill'` | `'custom_test'`
  final String stage;
  final String title;

  /// `'pass'` | `'warn'` | `'fail'`
  final String status;
  final String detail;
  final String? file;
  final int? line;

  bool get isFail => status == 'fail';
  bool get isWarn => status == 'warn';
  bool get isPass => status == 'pass';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'stage': stage,
        'title': title,
        'status': status,
        'detail': detail,
        if (file != null) 'file': file,
        if (line != null) 'line': line,
      };
}

/// Complete structured report from a 3-stage headless Mini-App automated test run:
/// 1) Static AST / JSON / relative import / banned-DOM checks
/// 2) Isolated headless runtime boot + render tree + UI outline + custom `runTests()`
/// 3) Registered AI Skill manifest & handler export checks
@immutable
class GbMiniAppTestReport {
  const GbMiniAppTestReport({
    required this.appId,
    required this.appName,
    required this.passed,
    required this.score,
    required this.checks,
    required this.syntaxErrors,
    required this.runtimeErrors,
    required this.consoleErrors,
    required this.renderedNodeCount,
    required this.interactiveCount,
    required this.uiOutline,
    required this.discoveredSkills,
    required this.elapsedMs,
    required this.testedAtMs,
  });

  final String appId;
  final String appName;
  final bool passed;
  final int score;
  final List<GbMiniAppTestCheck> checks;
  final List<String> syntaxErrors;
  final List<String> runtimeErrors;
  final List<String> consoleErrors;
  final int renderedNodeCount;
  final int interactiveCount;
  final String uiOutline;
  final List<GbMiniAppSkillSpec> discoveredSkills;
  final int elapsedMs;
  final int testedAtMs;

  int get failCount => checks.where((c) => c.isFail).length;
  int get warnCount => checks.where((c) => c.isWarn).length;
  int get passCount => checks.where((c) => c.isPass).length;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'appId': appId,
        'appName': appName,
        'passed': passed,
        'score': score,
        'passCount': passCount,
        'warnCount': warnCount,
        'failCount': failCount,
        'checks': [for (final c in checks) c.toJson()],
        'syntaxErrors': syntaxErrors,
        'runtimeErrors': runtimeErrors,
        'consoleErrors': consoleErrors,
        'renderedNodeCount': renderedNodeCount,
        'interactiveCount': interactiveCount,
        'uiOutline': uiOutline,
        'discoveredSkills': [for (final s in discoveredSkills) s.toJson()],
        'elapsedMs': elapsedMs,
        'testedAtMs': testedAtMs,
      };

  /// Formats a crisp, token-efficient feedback block for AI self-healing / auto-fix loops.
  String toAiFeedbackMarkdown() {
    final sb = StringBuffer();
    sb.writeln(
      '### 自动化测试报告：${passed ? "通过" : "未通过"}（评分 $score/100 · 通过 $passCount / 警告 $warnCount / 失败 $failCount · 耗时 ${elapsedMs}ms）',
    );
    if (syntaxErrors.isNotEmpty) {
      sb.writeln('\n#### 静态语法与模块错误');
      for (final e in syntaxErrors.take(12)) {
        sb.writeln('- $e');
      }
    }
    if (runtimeErrors.isNotEmpty) {
      sb.writeln('\n#### 运行时 / 渲染错误');
      for (final e in runtimeErrors.take(10)) {
        sb.writeln('- $e');
      }
    }
    if (consoleErrors.isNotEmpty) {
      sb.writeln('\n#### 控制台报错日志');
      for (final e in consoleErrors.take(8)) {
        sb.writeln('- $e');
      }
    }
    final failedChecks = checks.where((c) => c.isFail || c.isWarn).toList();
    if (failedChecks.isNotEmpty) {
      sb.writeln('\n#### 待修复/待优化检查项');
      for (final c in failedChecks.take(12)) {
        final loc = c.file != null
            ? ' (${c.file}${c.line != null ? ":${c.line}" : ""})'
            : '';
        sb.writeln('- [${c.isFail ? "FAIL" : "WARN"}] ${c.title}$loc：${c.detail}');
      }
    }
    if (uiOutline.trim().isNotEmpty) {
      sb.writeln('\n#### 实时渲染 UI 树摘要（共 $renderedNodeCount 节点，$interactiveCount 个交互控件）');
      sb.writeln('```text');
      sb.writeln(uiOutline.trim());
      sb.writeln('```');
    }
    return sb.toString().trim();
  }
}

/// Deterministic headless automated test & diagnostic suite for GrassBag Mini-Apps.
class GbMiniAppTestRunner {
  const GbMiniAppTestRunner._();

  static const Set<String> _interactiveTags = <String>{
    'Button',
    'Toggle',
    'TextField',
    'SecureField',
    'TextEditor',
    'SearchBar',
    'Slider',
    'Stepper',
    'Picker',
    'SegmentedControl',
    'DatePicker',
    'ColorPicker',
    'NavigationLink',
    'Link',
    'ShareLink',
    'Menu',
    'Chips',
    'RatingStars',
  };

  static final RegExp _bannedDomTagRe = RegExp(
    r'<\s*(div|span|p|h1|h2|h3|input|button|ul|li|table|form|a|img)\b',
  );
  static final RegExp _bannedDomApiRe = RegExp(
    r'\b(document\.(?:getElementById|querySelector|createElement|body)|window\.alert)\b',
  );
  static final RegExp _relativeImportRe = RegExp(
    r'''(?:import|export)\s+(?:[\s\S]*?\s+from\s+)?["'](\.{1,2}/[^"']+)["']''',
  );

  /// Executes the full 3-stage headless test suite on [package] (optionally overriding [files]).
  static Future<GbMiniAppTestReport> runFullSuite(
    GbMiniAppPackage package, {
    Map<String, String>? overrideFiles,
    GrassBagAppState? appState,
    Duration runtimeTimeout = const Duration(seconds: 6),
  }) async {
    final sw = Stopwatch()..start();
    final checks = <GbMiniAppTestCheck>[];
    final syntaxErrors = <String>[];
    final runtimeErrors = <String>[];
    final consoleErrors = <String>[];
    var renderedNodeCount = 0;
    var interactiveCount = 0;
    var uiOutline = '';

    final effectivePkg = overrideFiles != null
        ? package.copyWith(files: Map<String, String>.from(overrideFiles))
        : package;
    final files = effectivePkg.files;
    final discoveredSkills = GbMiniAppSkillSpec.extractFromPackage(effectivePkg);

    if (!effectivePkg.isScripting) {
      // Declarative GbUiProtocol JSON validation
      final rawJson = files['schema.json'] ?? effectivePkg.toPrettyJson();
      final val = GbMiniAppValidationResult.parseAndValidateJson(rawJson);
      if (!val.ok) {
        for (final e in val.errors) {
          syntaxErrors.add('schema.json: $e');
          checks.add(GbMiniAppTestCheck(
            id: 'json_syntax_${checks.length}',
            stage: 'syntax',
            title: '声明式协议校验',
            status: 'fail',
            detail: e,
            file: 'schema.json',
          ));
        }
      } else {
        checks.add(const GbMiniAppTestCheck(
          id: 'json_syntax_ok',
          stage: 'syntax',
          title: '声明式 JSON 协议校验',
          status: 'pass',
          detail: '协议版本、页面结构与状态绑定均合法',
          file: 'schema.json',
        ));
        final pageCount = effectivePkg.pages.length;
        renderedNodeCount = _countDeclarativeNodes(effectivePkg.pageById(effectivePkg.initialPage)?.body);
        checks.add(GbMiniAppTestCheck(
          id: 'json_pages',
          stage: 'ui',
          title: '页面树与节点完整性',
          status: renderedNodeCount > 0 ? 'pass' : 'fail',
          detail: '共 $pageCount 个页面，首页包含 $renderedNodeCount 个原生 UI 节点',
        ));
      }
      _checkDeclaredSkillsStatic(
        effectivePkg,
        discoveredSkills,
        checks,
        syntaxErrors,
      );
      return _finalizeReport(
        effectivePkg,
        checks: checks,
        syntaxErrors: syntaxErrors,
        runtimeErrors: runtimeErrors,
        consoleErrors: consoleErrors,
        renderedNodeCount: renderedNodeCount,
        interactiveCount: math.max(1, renderedNodeCount ~/ 4),
        uiOutline: uiOutline,
        discoveredSkills: discoveredSkills,
        elapsedMs: sw.elapsedMilliseconds,
      );
    }

    // -------------------------------------------------------------------------
    // Stage 1: Static AST, JSON, Import Graph, and Mobile Hygiene Checks
    // -------------------------------------------------------------------------
    var parsedCodeFiles = 0;
    for (final entry in files.entries) {
      final path = entry.key;
      final src = entry.value;
      final lower = path.toLowerCase();
      if (src.startsWith('data:') && src.length > 256) continue;

      if (lower.endsWith('.json')) {
        try {
          jsonDecode(src);
        } catch (e) {
          final msg = '$path: JSON 语法错误 ($e)';
          syntaxErrors.add(msg);
          checks.add(GbMiniAppTestCheck(
            id: 'json_$path',
            stage: 'syntax',
            title: 'JSON 校验 ($path)',
            status: 'fail',
            detail: e.toString(),
            file: path,
          ));
        }
        continue;
      }

      if (lower.endsWith('.tsx') ||
          lower.endsWith('.ts') ||
          lower.endsWith('.jsx') ||
          lower.endsWith('.js')) {
        parsedCodeFiles++;
        try {
          ScriptingParser.parse(src);
        } catch (e) {
          final lineMatch = RegExp(r'第\s*(\d+)\s*行|line\s*(\d+)', caseSensitive: false)
              .firstMatch(e.toString());
          final line = lineMatch != null
              ? int.tryParse(lineMatch.group(1) ?? lineMatch.group(2) ?? '')
              : null;
          final msg = '$path: $e';
          syntaxErrors.add(msg);
          checks.add(GbMiniAppTestCheck(
            id: 'ast_$path',
            stage: 'syntax',
            title: 'AST 语法检查 ($path)',
            status: 'fail',
            detail: e.toString(),
            file: path,
            line: line,
          ));
        }

        // Check broken relative module imports
        for (final m in _relativeImportRe.allMatches(src)) {
          final spec = m.group(1) ?? '';
          if (spec.isEmpty) continue;
          if (!_resolveRelativeExists(path, spec, files)) {
            final msg = '$path: 无法解析相对模块 "$spec"';
            syntaxErrors.add(msg);
            checks.add(GbMiniAppTestCheck(
              id: 'import_${path}_$spec',
              stage: 'syntax',
              title: '模块导入检查 ($path)',
              status: 'fail',
              detail: '相对路径 "$spec" 未在工程文件中找到对应模块',
              file: path,
            ));
          }
        }

        // Check banned browser DOM primitives
        final domTag = _bannedDomTagRe.firstMatch(src);
        if (domTag != null) {
          checks.add(GbMiniAppTestCheck(
            id: 'dom_tag_$path',
            stage: 'ui',
            title: '原生组件规范检查 ($path)',
            status: 'warn',
            detail: '检测到 HTML 标签 <${domTag.group(1)}>，请改用原生 VStack/HStack/Text/Button 等组件以获得最佳渲染效果',
            file: path,
          ));
        }
        final domApi = _bannedDomApiRe.firstMatch(src);
        if (domApi != null) {
          checks.add(GbMiniAppTestCheck(
            id: 'dom_api_$path',
            stage: 'ui',
            title: '无 DOM 依赖检查 ($path)',
            status: 'fail',
            detail: '检测到浏览器 DOM API "${domApi.group(1)}"，小程序运行在原生引擎中，请改用 React 状态或 Dialog/Storage API',
            file: path,
          ));
          syntaxErrors.add('$path: 不支持的浏览器 DOM API "${domApi.group(1)}"');
        }
      }
    }

    if (syntaxErrors.isEmpty) {
      checks.add(GbMiniAppTestCheck(
        id: 'syntax_all_pass',
        stage: 'syntax',
        title: '静态语法与多文件依赖校验',
        status: 'pass',
        detail: '已通过全部 $parsedCodeFiles 个代码文件 AST 解析与相对导入检查',
      ));
    }

    // -------------------------------------------------------------------------
    // Stage 2: Headless Isolated Runtime Boot, VNode Render & Custom Self-Tests
    // -------------------------------------------------------------------------
    if (syntaxErrors.isEmpty) {
      final bridge = MiniAppHostBridge(
        package: effectivePkg,
        readAppState: () => appState,
        persistKv: false,
      );
      final engine = ScriptingEngine(
        files: files,
        entryFile: effectivePkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      try {
        await bridge.hydrate();
        await engine.start().timeout(runtimeTimeout);
        // Allow 1 microtask turn for initial useEffect / async init
        await Future<void>.delayed(const Duration(milliseconds: 25));

        if (engine.lastError != null && engine.lastError!.trim().isNotEmpty) {
          runtimeErrors.add(engine.lastError!.trim());
          checks.add(GbMiniAppTestCheck(
            id: 'runtime_boot',
            stage: 'runtime',
            title: '沙箱启动执行',
            status: 'fail',
            detail: engine.lastError!.trim(),
            file: effectivePkg.entryFile,
          ));
        } else {
          checks.add(GbMiniAppTestCheck(
            id: 'runtime_boot',
            stage: 'runtime',
            title: '沙箱启动执行',
            status: 'pass',
            detail: '入口 ${effectivePkg.entryFile} 无异常启动完成',
            file: effectivePkg.entryFile,
          ));
        }

        final tree = engine.renderResolvedTree();
        if (engine.lastError != null &&
            engine.lastError!.trim().isNotEmpty &&
            !runtimeErrors.contains(engine.lastError!.trim())) {
          runtimeErrors.add(engine.lastError!.trim());
        }

        for (final log in engine.consoleEntries) {
          if (log.level == 'error') {
            consoleErrors.add(log.message);
          }
        }

        if (tree == null) {
          runtimeErrors.add('入口文件未呈现任何视图树（请调用 Navigation.present(<App />) 或 export default function App()）');
          checks.add(GbMiniAppTestCheck(
            id: 'render_tree',
            stage: 'ui',
            title: '首屏 UI 树渲染检查',
            status: 'fail',
            detail: '渲染结果为空，未检测到 Navigation.present(...) 或默认导出组件',
            file: effectivePkg.entryFile,
          ));
        } else {
          final outlineBuf = StringBuffer();
          final stats = _walkVNode(tree, outlineBuf, 0, maxLines: 28);
          renderedNodeCount = stats.nodes;
          interactiveCount = stats.interactive;
          uiOutline = outlineBuf.toString();
          checks.add(GbMiniAppTestCheck(
            id: 'render_tree',
            stage: 'ui',
            title: '首屏 UI 树渲染检查',
            status: renderedNodeCount > 0 ? 'pass' : 'fail',
            detail: '成功渲染 $renderedNodeCount 个原生组件节点，含 $interactiveCount 个可交互控件',
            file: effectivePkg.entryFile,
          ));
          if (interactiveCount == 0 && renderedNodeCount > 2) {
            checks.add(const GbMiniAppTestCheck(
              id: 'ui_interactivity',
              stage: 'ui',
              title: '交互完整性提示',
              status: 'warn',
              detail: '当前首屏未检测到按钮/输入框/开关等交互控件，建议补充可交互操作以提升移动端实用性',
            ));
          }
        }

        if (consoleErrors.isNotEmpty) {
          checks.add(GbMiniAppTestCheck(
            id: 'console_errors',
            stage: 'runtime',
            title: '运行时控制台错误检查',
            status: 'fail',
            detail: '捕获 ${consoleErrors.length} 条 console.error：${consoleErrors.first}',
          ));
        }

        // Run optional custom `runTests()` / `__test__()` exported by entry or `tests/smoke.test.ts`
        await _runCustomSelfTests(engine, files, effectivePkg.entryFile, checks, runtimeErrors);

        // Stage 3: Verify declared + runtime-registered Skills
        await _verifyScriptingSkills(
          engine: engine,
          bridge: bridge,
          pkg: effectivePkg,
          declaredSkills: discoveredSkills,
          checks: checks,
          runtimeErrors: runtimeErrors,
        );
      } on TimeoutException {
        runtimeErrors.add('小程序启动超时（>${runtimeTimeout.inSeconds}s），可能存在死循环或阻塞调用');
        checks.add(GbMiniAppTestCheck(
          id: 'runtime_timeout',
          stage: 'runtime',
          title: '沙箱启动耗时检查',
          status: 'fail',
          detail: '启动超过 ${runtimeTimeout.inSeconds} 秒，已中止执行',
          file: effectivePkg.entryFile,
        ));
      } catch (e) {
        runtimeErrors.add(e.toString());
        checks.add(GbMiniAppTestCheck(
          id: 'runtime_exception',
          stage: 'runtime',
          title: '沙箱运行时异常',
          status: 'fail',
          detail: e.toString(),
          file: effectivePkg.entryFile,
        ));
      } finally {
        engine.dispose();
        bridge.dispose();
      }
    } else {
      _checkDeclaredSkillsStatic(effectivePkg, discoveredSkills, checks, syntaxErrors);
    }

    return _finalizeReport(
      effectivePkg,
      checks: checks,
      syntaxErrors: syntaxErrors,
      runtimeErrors: runtimeErrors,
      consoleErrors: consoleErrors,
      renderedNodeCount: renderedNodeCount,
      interactiveCount: interactiveCount,
      uiOutline: uiOutline,
      discoveredSkills: discoveredSkills,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  static Future<void> _runCustomSelfTests(
    ScriptingEngine engine,
    Map<String, String> files,
    String entryFile,
    List<GbMiniAppTestCheck> checks,
    List<String> runtimeErrors,
  ) async {
    final testCandidates = <String>[
      for (final p in files.keys)
        if (p.toLowerCase().endsWith('.test.ts') ||
            p.toLowerCase().endsWith('.test.tsx') ||
            p.toLowerCase().endsWith('.spec.ts'))
          p,
      entryFile,
    ];
    for (final mod in testCandidates) {
      if (!files.containsKey(mod)) continue;
      final src = files[mod]!;
      if (!src.contains('runTests') && !src.contains('__test__')) continue;
      try {
        final exports = await engine.loadModuleExports(mod);
        final fn = exports['runTests'] ?? exports['__test__'];
        if (fn is! ScriptingCallable) continue;
        final res = await fn.callAsync(const []).timeout(const Duration(seconds: 4));
        final resolved = res is ScriptingPromise ? await res.future : res;
        if (resolved == false || (resolved is Map && resolved['ok'] == false)) {
          final reason = resolved is Map ? (resolved['error'] ?? resolved['message'] ?? '自定义测试返回失败').toString() : 'runTests() 返回 false';
          runtimeErrors.add('$mod: $reason');
          checks.add(GbMiniAppTestCheck(
            id: 'custom_test_$mod',
            stage: 'custom_test',
            title: '自定义测试套件 ($mod)',
            status: 'fail',
            detail: reason,
            file: mod,
          ));
        } else {
          final summary = resolved is Map && resolved['summary'] != null
              ? resolved['summary'].toString()
              : '自定义测试函数执行通过';
          checks.add(GbMiniAppTestCheck(
            id: 'custom_test_$mod',
            stage: 'custom_test',
            title: '自定义测试套件 ($mod)',
            status: 'pass',
            detail: summary,
            file: mod,
          ));
        }
      } catch (e) {
        runtimeErrors.add('$mod runTests 异常: $e');
        checks.add(GbMiniAppTestCheck(
          id: 'custom_test_$mod',
          stage: 'custom_test',
          title: '自定义测试套件 ($mod)',
          status: 'fail',
          detail: e.toString(),
          file: mod,
        ));
      }
    }
  }

  static Future<void> _verifyScriptingSkills({
    required ScriptingEngine engine,
    required MiniAppHostBridge bridge,
    required GbMiniAppPackage pkg,
    required List<GbMiniAppSkillSpec> declaredSkills,
    required List<GbMiniAppTestCheck> checks,
    required List<String> runtimeErrors,
  }) async {
    if (declaredSkills.isEmpty && bridge.runtimeSkills.isEmpty) return;
    final verified = <String>{};
    for (final s in declaredSkills) {
      verified.add(s.id);
      if (s.mode == 'foreground') {
        checks.add(GbMiniAppTestCheck(
          id: 'skill_${s.id}',
          stage: 'skill',
          title: 'AI 技能校验：${s.name} (${s.id})',
          status: 'pass',
          detail: '前台打开模式技能配置合法（${s.parameters.length} 个参数）',
        ));
        continue;
      }
      final targetMod = pkg.files.containsKey(s.entryFile)
          ? s.entryFile
          : (pkg.files.containsKey('skills.ts') ? 'skills.ts' : pkg.entryFile);
      try {
        final exports = await engine.loadModuleExports(targetMod);
        final hasExport = exports[s.effectiveHandlerName] is ScriptingCallable ||
            (exports['default'] is Map &&
                (exports['default'] as Map)[s.effectiveHandlerName] is ScriptingCallable) ||
            exports['runSkill'] is ScriptingCallable ||
            bridge.runtimeSkills.containsKey(s.id);
        if (!hasExport) {
          final err = '未在 $targetMod 找到技能处理函数 "${s.effectiveHandlerName}"';
          runtimeErrors.add(err);
          checks.add(GbMiniAppTestCheck(
            id: 'skill_${s.id}',
            stage: 'skill',
            title: 'AI 技能校验：${s.name} (${s.id})',
            status: 'fail',
            detail: err,
            file: targetMod,
          ));
        } else {
          checks.add(GbMiniAppTestCheck(
            id: 'skill_${s.id}',
            stage: 'skill',
            title: 'AI 技能校验：${s.name} (${s.id})',
            status: 'pass',
            detail: '入口 $targetMod · 处理函数 ${s.effectiveHandlerName} 就绪（${s.parameters.length} 个参数）',
            file: targetMod,
          ));
        }
      } catch (e) {
        runtimeErrors.add('技能模块 $targetMod 加载失败: $e');
        checks.add(GbMiniAppTestCheck(
          id: 'skill_${s.id}',
          stage: 'skill',
          title: 'AI 技能校验：${s.name} (${s.id})',
          status: 'fail',
          detail: '加载 $targetMod 失败：$e',
          file: targetMod,
        ));
      }
    }
    for (final rt in bridge.runtimeSkills.entries) {
      if (verified.contains(rt.key)) continue;
      checks.add(GbMiniAppTestCheck(
        id: 'skill_rt_${rt.key}',
        stage: 'skill',
        title: 'AI 运行时注册技能：${rt.key}',
        status: 'pass',
        detail: '已通过 GrassBag.skills.register 动态注册处理函数',
      ));
    }
  }

  static void _checkDeclaredSkillsStatic(
    GbMiniAppPackage pkg,
    List<GbMiniAppSkillSpec> skills,
    List<GbMiniAppTestCheck> checks,
    List<String> syntaxErrors,
  ) {
    for (final s in skills) {
      if (pkg.isScripting && s.mode != 'foreground' && !pkg.files.containsKey(s.entryFile) && !pkg.files.containsKey(pkg.entryFile)) {
        syntaxErrors.add('技能 "${s.id}" 引用的入口文件 ${s.entryFile} 不存在');
        checks.add(GbMiniAppTestCheck(
          id: 'skill_static_${s.id}',
          stage: 'skill',
          title: 'AI 技能声明：${s.name}',
          status: 'fail',
          detail: '缺少技能文件 ${s.entryFile}',
        ));
      } else {
        checks.add(GbMiniAppTestCheck(
          id: 'skill_static_${s.id}',
          stage: 'skill',
          title: 'AI 技能声明：${s.name}',
          status: 'pass',
          detail: '已声明技能 ${s.qualifiedId}（${s.parameters.length} 个参数）',
        ));
      }
    }
  }

  static ({int nodes, int interactive}) _walkVNode(
    ScriptingVNode node,
    StringBuffer outline,
    int depth, {
    required int maxLines,
    List<int>? lineCounter,
  }) {
    final counter = lineCounter ?? <int>[0];
    var totalNodes = 0;
    var totalInteractive = 0;
    if (!node.isFragment && node.tag.isNotEmpty) {
      totalNodes++;
      final isInteractive = _interactiveTags.contains(node.tag) ||
          node.props['onTapGesture'] != null ||
          node.props['action'] != null;
      if (isInteractive) totalInteractive++;
      if (counter[0] < maxLines && depth <= 5) {
        final indent = '  ' * depth;
        final label = (node.props['title'] ??
                node.props['navigationTitle'] ??
                node.props['label'] ??
                node.props['header'] ??
                node.props['placeholder'] ??
                _firstTextChild(node))
            ?.toString()
            .replaceAll('\n', ' ')
            .trim();
        final shortLabel = (label != null && label.isNotEmpty)
            ? ' "${label.length > 26 ? '${label.substring(0, 26)}…' : label}"'
            : '';
        outline.writeln('$indent<${node.tag}$shortLabel>');
        counter[0]++;
      }
    }
    for (final child in node.children) {
      if (child is ScriptingVNode) {
        final sub = _walkVNode(
          child,
          outline,
          node.isFragment ? depth : depth + 1,
          maxLines: maxLines,
          lineCounter: counter,
        );
        totalNodes += sub.nodes;
        totalInteractive += sub.interactive;
      }
    }
    return (nodes: totalNodes, interactive: totalInteractive);
  }

  static String? _firstTextChild(ScriptingVNode node) {
    for (final c in node.children) {
      if (c is String && c.trim().isNotEmpty) return c.trim();
    }
    return null;
  }

  static int _countDeclarativeNodes(Map<String, dynamic>? node) {
    if (node == null) return 0;
    var count = 1;
    final children = node['children'];
    if (children is List) {
      for (final c in children) {
        if (c is Map) count += _countDeclarativeNodes(Map<String, dynamic>.from(c));
      }
    }
    final body = node['body'];
    if (body is Map) count += _countDeclarativeNodes(Map<String, dynamic>.from(body));
    return count;
  }

  static bool _resolveRelativeExists(
    String fromFile,
    String specifier,
    Map<String, String> files,
  ) {
    final fromDir = fromFile.contains('/') ? fromFile.substring(0, fromFile.lastIndexOf('/')) : '';
    final combined = fromDir.isEmpty ? specifier : '$fromDir/$specifier';
    final segs = <String>[];
    for (final part in combined.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (segs.isNotEmpty) segs.removeLast();
      } else {
        segs.add(part);
      }
    }
    final base = segs.join('/');
    if (files.containsKey(base)) return true;
    const exts = ['.tsx', '.ts', '.jsx', '.js', '.json'];
    for (final ext in exts) {
      if (files.containsKey('$base$ext')) return true;
    }
    for (final ext in exts) {
      if (files.containsKey('$base/index$ext')) return true;
    }
    return false;
  }

  static GbMiniAppTestReport _finalizeReport(
    GbMiniAppPackage pkg, {
    required List<GbMiniAppTestCheck> checks,
    required List<String> syntaxErrors,
    required List<String> runtimeErrors,
    required List<String> consoleErrors,
    required int renderedNodeCount,
    required int interactiveCount,
    required String uiOutline,
    required List<GbMiniAppSkillSpec> discoveredSkills,
    required int elapsedMs,
  }) {
    final fails = checks.where((c) => c.isFail).length;
    final warns = checks.where((c) => c.isWarn).length;
    final passed = fails == 0 && syntaxErrors.isEmpty && runtimeErrors.isEmpty;
    final rawScore = 100 - fails * 28 - warns * 8;
    final score = rawScore.clamp(0, 100);
    return GbMiniAppTestReport(
      appId: pkg.id,
      appName: pkg.name,
      passed: passed,
      score: score,
      checks: List<GbMiniAppTestCheck>.unmodifiable(checks),
      syntaxErrors: List<String>.unmodifiable(syntaxErrors),
      runtimeErrors: List<String>.unmodifiable(runtimeErrors),
      consoleErrors: List<String>.unmodifiable(consoleErrors),
      renderedNodeCount: renderedNodeCount,
      interactiveCount: interactiveCount,
      uiOutline: uiOutline,
      discoveredSkills: List<GbMiniAppSkillSpec>.unmodifiable(discoveredSkills),
      elapsedMs: elapsedMs,
      testedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Unified local RPC dispatcher handling DSH `miniapp_*` tool calls pushed over
  /// `dsh-gbridge` (`StreamHub` channel `host`, type `miniapp.rpc`)!
  static Future<Map<String, dynamic>> handleDshMiniAppRpc({
    required String op,
    required Map<String, dynamic> payload,
    GrassBagAppState? appState,
    GrassBagController? appController,
  }) async {
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    switch (op) {
      case 'list':
        return <String, dynamic>{
          'ok': true,
          ...GbMiniAppSkillRegistry.instance.buildCatalogPayload(),
        };

      case 'call_skill':
        final appId = (payload['appId'] ?? '').toString().trim();
        final skillId = (payload['skillId'] ?? '').toString().trim();
        final rawArgs = payload['args'];
        final args = rawArgs is Map ? Map<String, dynamic>.from(rawArgs) : <String, dynamic>{};
        final res = await GbMiniAppSkillRegistry.instance.invokeSkill(
          appId: appId,
          skillId: skillId,
          args: args,
          caller: 'dsh_ai',
          appState: appState,
          appController: appController,
        );
        return res.toJson();

      case 'test':
        final appId = (payload['appId'] ?? '').toString().trim();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        final report = await runFullSuite(pkg, appState: appState);
        return <String, dynamic>{
          'ok': report.passed,
          'report': report.toJson(),
          'markdown': report.toAiFeedbackMarkdown(),
        };

      case 'inspect':
        final appId = (payload['appId'] ?? '').toString().trim();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        final includeFiles = payload['includeFiles'] != false;
        final skills = GbMiniAppSkillRegistry.instance.skillsForApp(pkg.id);
        return <String, dynamic>{
          'ok': true,
          'app': <String, dynamic>{
            'id': pkg.id,
            'name': pkg.name,
            'subtitle': pkg.subtitle,
            'icon': pkg.icon,
            'accent': pkg.accent,
            'runtimeKind': pkg.runtimeKind.name,
            'entryFile': pkg.entryFile,
            'widgetFile': pkg.widgetFile,
            'builtIn': pkg.builtIn,
          },
          'skills': [for (final s in skills) s.toJson()],
          if (includeFiles)
            'files': <String, String>{
              for (final e in pkg.files.entries)
                e.key: (e.value.startsWith('data:') && e.value.length > 256)
                    ? '[binary data-url, ${e.value.length} chars]'
                    : e.value,
            },
        };

      case 'open':
        final appId = (payload['appId'] ?? '').toString().trim();
        final mode = (payload['mode'] ?? 'run').toString().trim().toLowerCase();
        final pkg = GbMiniAppRegistry.instance.findById(appId);
        if (pkg == null) {
          return <String, dynamic>{'ok': false, 'error': '未找到小程序 "$appId"'};
        }
        if (mode == 'ide' || mode == 'studio' || mode == 'edit') {
          appController?.requestLaunchMiniApp(pkg, openInStudioIde: true);
        } else {
          appController?.requestLaunchMiniApp(pkg);
        }
        return <String, dynamic>{
          'ok': true,
          'appId': pkg.id,
          'name': pkg.name,
          'mode': mode,
          'message': mode == 'ide' || mode == 'studio' || mode == 'edit'
              ? '已在设备上打开小程序「${pkg.name}」的 Studio IDE'
              : '已在设备上运行小程序「${pkg.name}」',
        };

      case 'build':
        return _handleBuildRpc(
          payload: payload,
          appState: appState,
          appController: appController,
        );

      default:
        return <String, dynamic>{'ok': false, 'error': '不支持的 miniapp RPC 操作: $op'};
    }
  }

  static Future<Map<String, dynamic>> _handleBuildRpc({
    required Map<String, dynamic> payload,
    GrassBagAppState? appState,
    GrassBagController? appController,
  }) async {
    final rawId = (payload['appId'] ?? payload['id'] ?? '').toString().trim();
    final name = (payload['name'] ?? '').toString().trim();
    final description = (payload['description'] ?? payload['subtitle'] ?? '').toString().trim();
    final icon = (payload['icon'] ?? '').toString().trim();
    final accent = (payload['accent'] ?? payload['color'] ?? '').toString().trim();
    final entryFile = (payload['entryFile'] ?? 'index.tsx').toString().trim();
    final rawFiles = payload['files'];
    final rawDeletes = payload['deleteFiles'];
    final openAfter = payload['openAfter'] == true;
    final runTests = payload['runTests'] != false;

    final existing = rawId.isNotEmpty ? GbMiniAppRegistry.instance.findById(rawId) : null;
    final mergedFiles = <String, String>{
      if (existing != null) ...existing.files,
    };
    if (rawFiles is Map) {
      for (final e in rawFiles.entries) {
        final k = e.key.toString().trim();
        if (k.isNotEmpty && e.value != null) {
          mergedFiles[k] = e.value.toString();
        }
      }
    }
    if (rawDeletes is List) {
      for (final d in rawDeletes) {
        mergedFiles.remove(d.toString().trim());
      }
    }
    if (mergedFiles.isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'error': 'miniapp_build 需要至少提供一个源码文件（如 files: { "index.tsx": "..." }）',
      };
    }

    final resolvedId = rawId.isNotEmpty
        ? rawId.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '-').toLowerCase()
        : (existing?.id ?? 'app-${DateTime.now().millisecondsSinceEpoch % 100000}');
    final resolvedEntry = mergedFiles.containsKey(entryFile)
        ? entryFile
        : (mergedFiles.containsKey('index.tsx')
            ? 'index.tsx'
            : mergedFiles.keys.firstWhere(
                (k) => k.endsWith('.tsx') || k.endsWith('.ts') || k.endsWith('.js'),
                orElse: () => mergedFiles.keys.first,
              ));

    // Extract optional metadata / skills from `script.json`
    Map<String, dynamic> meta = Map<String, dynamic>.from(existing?.scriptingMeta ?? const {});
    if (mergedFiles.containsKey('script.json')) {
      try {
        final parsed = jsonDecode(mergedFiles['script.json']!);
        if (parsed is Map) {
          meta = Map<String, dynamic>.from(parsed);
        }
      } catch (_) {}
    }
    if (payload['skills'] is List) {
      meta['skills'] = payload['skills'];
    }
    final resolvedName = name.isNotEmpty
        ? name
        : (meta['name']?.toString().trim().isNotEmpty == true
            ? meta['name'].toString().trim()
            : (existing?.name ?? resolvedId));
    final resolvedDesc = description.isNotEmpty
        ? description
        : (meta['description']?.toString().trim() ?? existing?.subtitle ?? '');
    final resolvedIcon = icon.isNotEmpty
        ? icon
        : (meta['icon']?.toString().trim().isNotEmpty == true
            ? meta['icon'].toString().trim()
            : (existing?.icon ?? 'sparkles'));
    final resolvedAccent = accent.isNotEmpty
        ? accent
        : (meta['color']?.toString().trim().isNotEmpty == true
            ? meta['color'].toString().trim()
            : (existing?.accent ?? 'teal'));

    var pkg = GbMiniAppPackage(
      id: resolvedId,
      name: resolvedName,
      subtitle: resolvedDesc,
      icon: resolvedIcon,
      accent: resolvedAccent,
      version: existing?.version ?? '1.0.0',
      author: existing?.author ?? 'AI 协作构建',
      builtIn: false,
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      initialPage: 'home',
      pages: const <String, GbMiniAppPageSpec>{},
      entryFile: resolvedEntry,
      widgetFile: mergedFiles.containsKey('widget.tsx') ? 'widget.tsx' : existing?.widgetFile,
      files: mergedFiles,
      permissions: existing?.permissions ?? const <String>[],
      scriptingMeta: meta,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );

    if (!mergedFiles.containsKey('script.json')) {
      final withManifest = Map<String, String>.from(mergedFiles);
      withManifest['script.json'] = const JsonEncoder.withIndent('  ').convert(
        ScriptingPackageImporter.buildScriptJson(pkg),
      );
      pkg = pkg.copyWith(files: withManifest);
    }

    await GbMiniAppRegistry.instance.upsertCustomApp(pkg);
    await GbMiniAppSkillRegistry.instance.ensureLoaded();

    GbMiniAppTestReport? report;
    if (runTests) {
      report = await runFullSuite(pkg, appState: appState);
    }
    if (openAfter && (report == null || report.passed)) {
      appController?.requestLaunchMiniApp(pkg);
    }

    final skills = GbMiniAppSkillRegistry.instance.skillsForApp(pkg.id);
    return <String, dynamic>{
      'ok': report == null || report.passed,
      'saved': true,
      'appId': pkg.id,
      'name': pkg.name,
      'fileCount': pkg.files.length,
      'skills': [for (final s in skills) s.toJson()],
      if (report != null) 'testReport': report.toJson(),
      if (report != null) 'testMarkdown': report.toAiFeedbackMarkdown(),
      if (openAfter && (report == null || report.passed)) 'opened': true,
    };
  }
}
