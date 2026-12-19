import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/mini_app_import_plan.dart';
import '../../ui_adapter/mini_app_permissions.dart';
import '../../ui_adapter/ui_viewport.dart';
import 'mini_app_changes_page.dart';

/// Comparison is local and read-only. An untrusted archive cannot nominate
/// another project by ID, supply either navigation target, or inherit a grant.
class MiniAppImportComparison extends StatelessWidget {
  const MiniAppImportComparison({
    super.key,
    required this.item,
    required this.added,
    required this.openDetails,
  });
  final MiniAppImportItem item;
  final List<GbMiniAppPermission> added;
  final ValueChanged<Widget> openDetails;

  static String _version(String version) =>
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9.+_-]{0,39}$').hasMatch(version) ? version : '未标明';

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final next = item.source;
    final previous = item.previous;
    final secondary = TextStyle(color: t.text2, fontSize: 13, height: 1.45);
    final label = previous != null
        ? '本机 ${_version(previous.version)} · 导入 ${_version(next.version)}'
        : '导入版本 ${_version(next.version)}';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(label, style: secondary),
      if (item.renamed) ...[
        Divider(color: t.sep, height: 20, thickness: 0.5),
        Text('另存为「${item.localName}」',
            style: TextStyle(color: t.text, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        Text(
            item.sameNameCount > 1
                ? '本机已有多个同名项目，无法唯一比较。原项目仍需手动改名才能使用链接。'
                : previous != null
                    ? '来源可能不同，原项目和试用链接不变。'
                    : '已避开重名或无法用于试用链接的名称。',
            style: secondary),
      ],
      if (previous != null) ...[
        if (previous.runtimeKind != next.runtimeKind) ...[
          const SizedBox(height: 4),
          Text('项目格式不同，无法逐文件比较。', style: secondary),
        ],
        if (added.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text('新增权限：${added.map((p) => p.label).join('、')}',
              style: secondary.copyWith(color: t.warn)),
        ],
        if (item.canCompareFiles) ...[
          if (previous.entryFile != next.entryFile) ...[
            const SizedBox(height: 4),
            Text('入口不同：${previous.entryFile} → ${next.entryFile}', style: secondary),
          ],
          if (item.differences.isEmpty) ...[
            const SizedBox(height: 4),
            Text('包内文件内容相同', style: secondary),
          ] else ...[
            const SizedBox(height: 10),
            ImportDetailButton(
                label: '查看 ${item.differences.length} 个文件差异',
                onTap: () {
                  final paths = item.differences;
                  if (paths.length == 1 && !_binary(item, paths.single)) {
                    openDetails(_file(item, paths.single));
                  } else {
                    openDetails(ImportDetailsPage(item: item, openDetails: openDetails));
                  }
                }),
          ],
        ],
      ],
    ]);
  }
}

bool _binary(MiniAppImportItem item, String path) => [
      item.previous?.files[path],
      item.source.files[path]
    ].any((s) => s != null && s.startsWith('data:') && s.contains(';base64,'));

Widget _file(MiniAppImportItem item, String path) => MiniAppChangesPage(
    path: path, before: item.previous!.files[path], after: item.source.files[path]);

class ImportDetailButton extends StatelessWidget {
  const ImportDetailButton({super.key, required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final row = GrassBagFresnelGlassSurface(
      borderRadius: 14,
      innerWell: true,
      elevated: false,
      paintTopSheen: false,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 24),
        child: Row(children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: highContrast ? t.text : t.primary,
                fontSize: 14,
                fontWeight: FontWeight.w600,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            CupertinoIcons.chevron_right,
            size: 15,
            color: highContrast ? t.text2 : t.text3,
          ),
        ]),
      ),
    );
    return Semantics(
      button: true,
      label: label,
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.972,
        borderRadius: 14,
        minHitHeight: 48,
        child: row,
      ),
    );
  }
}

/// A large collection can contain hundreds of diagnostics or files. Do not
/// silently truncate the review, build every row, or render raw binary data.
class ImportDetailsPage extends StatelessWidget {
  const ImportDetailsPage(
      {super.key, this.item, this.issues = const [], required this.openDetails});
  final MiniAppImportItem? item;
  final List<String> issues;
  final ValueChanged<Widget> openDetails;

  static const int _eagerGroupThreshold = 40;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);
    final metrics = GbViewportMetrics.of(context);
    final entry = item;
    final files = entry?.differences;
    final count = files?.length ?? issues.length;
    final title = entry == null ? '检查结果' : '文件差异';
    final dividerIndent = entry == null ? 16.0 : 56.0;
    final padding = EdgeInsets.fromLTRB(
      16 + metrics.viewPadding.left,
      metrics.contentTopClearance,
      16 + metrics.viewPadding.right,
      28 + metrics.bottomSafeInset,
    );

    Widget sectionCaption() => Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 6, 10),
          child: Text(
            entry == null ? '共 $count 条检查结果 · 只读' : '共 $count 个差异文件 · 只读',
            style: TextStyle(
              color: t.text2,
              fontSize: 13,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.1,
            ),
          ),
        );

    Widget rowAt(int i) {
      if (entry == null) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: SelectableText(
            '${i + 1}. ${issues[i]}',
            style: TextStyle(fontSize: 13.5, color: t.text, height: 1.5),
          ),
        );
      }
      final path = files![i];
      final onlyLocal = !entry.source.files.containsKey(path);
      final onlyIncoming = !entry.previous!.files.containsKey(path);
      final kind = onlyLocal
          ? '仅本机'
          : onlyIncoming
              ? '仅导入包'
              : '内容不同';
      final binary = _binary(entry, path);
      final badgeColor = onlyLocal
          ? t.err
          : onlyIncoming
              ? t.ok
              : t.warn;
      final badgeBg = onlyLocal
          ? t.errSoft
          : onlyIncoming
              ? t.okSoft
              : t.warnSoft;
      final badgeIcon = onlyLocal
          ? CupertinoIcons.minus
          : onlyIncoming
              ? CupertinoIcons.plus
              : CupertinoIcons.pencil;

      final rowContent = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            ExcludeSemantics(
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: badgeBg,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: Icon(badgeIcon, size: 14, color: badgeColor),
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    path,
                    style: TextStyle(
                      color: t.text,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    binary ? '$kind · 二进制文件' : kind,
                    style: TextStyle(
                      color: t.text2,
                      fontSize: 12.5,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            if (!binary) ...[
              const SizedBox(width: 8),
              Icon(CupertinoIcons.chevron_right, size: 15, color: t.text3),
            ],
          ],
        ),
      );

      if (binary) {
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 54),
          child: rowContent,
        );
      }
      return Semantics(
        button: true,
        child: GrassBagSpringTap(
          onTap: () => openDetails(_file(entry, path)),
          pressedScale: 0.985,
          minHitHeight: 54,
          child: rowContent,
        ),
      );
    }

    Widget scrollBody;
    if (count == 0) {
      scrollBody = ListView(
        primary: false,
        padding: padding,
        children: [
          GrassBagNeutralGlassCard(
            borderRadius: 20,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
            child: Center(
              child: Text(
                '没有可显示的记录',
                style: TextStyle(color: t.text2, fontSize: 14),
              ),
            ),
          ),
        ],
      );
    } else if (count <= _eagerGroupThreshold) {
      scrollBody = ListView(
        primary: false,
        padding: padding,
        children: [
          sectionCaption(),
          GrassBagNeutralGlassCard(
            borderRadius: 20,
            padding: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < count; i++) ...[
                  if (i > 0) _InsetHairline(indent: dividerIndent, color: t.sep),
                  rowAt(i),
                ],
              ],
            ),
          ),
        ],
      );
    } else {
      scrollBody = ListView.builder(
        primary: false,
        padding: padding,
        itemCount: count + 1,
        itemBuilder: (ctx, i) {
          if (i == 0) return sectionCaption();
          final idx = i - 1;
          return _GroupedListSlice(
            isFirst: idx == 0,
            isLast: idx == count - 1,
            showDivider: idx > 0,
            dividerIndent: dividerIndent,
            child: rowAt(idx),
          );
        },
      );
    }

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, progress) => Stack(
            children: [
              Positioned.fill(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 820),
                    child: scrollBody,
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: title,
                  tier: tier,
                  scrollProgressListenable: progress,
                  onBack: () => Navigator.of(context).maybePop(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InsetHairline extends StatelessWidget {
  const _InsetHairline({required this.indent, required this.color});
  final double indent;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(left: indent, right: 16),
      child: ColoredBox(
        color: color,
        child: const SizedBox(height: 0.5, width: double.infinity),
      ),
    );
  }
}

/// Seamless slice of a superellipse grouped surface for large lazy [ListView.builder]
/// lists (hundreds of files or diagnostics) without building every row up front.
class _GroupedListSlice extends StatelessWidget {
  const _GroupedListSlice({
    required this.isFirst,
    required this.isLast,
    required this.showDivider,
    required this.dividerIndent,
    required this.child,
  });

  final bool isFirst;
  final bool isLast;
  final bool showDivider;
  final double dividerIndent;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final style = GrassBagIos27Style.of(context);
    final radius = style.miniTheme?.radii.lg ?? 20.0;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showDivider) _InsetHairline(indent: dividerIndent, color: t.sep),
        child,
      ],
    );
    if (isFirst && isLast) {
      return GrassBagNeutralGlassCard(
        borderRadius: radius,
        padding: EdgeInsets.zero,
        child: content,
      );
    }
    return CustomPaint(
      painter: _GroupedSlicePainter(
        color: style.surface,
        borderColor: style.border,
        borderWidth: style.borderWidth,
        radius: radius,
        isFirst: isFirst,
        isLast: isLast,
      ),
      child: isFirst || isLast
          ? ClipRSuperellipse(
              borderRadius: BorderRadius.vertical(
                top: isFirst ? Radius.circular(radius) : Radius.zero,
                bottom: isLast ? Radius.circular(radius) : Radius.zero,
              ),
              child: content,
            )
          : content,
    );
  }
}

class _GroupedSlicePainter extends CustomPainter {
  const _GroupedSlicePainter({
    required this.color,
    required this.borderColor,
    required this.borderWidth,
    required this.radius,
    required this.isFirst,
    required this.isLast,
  });

  final Color color;
  final Color borderColor;
  final double borderWidth;
  final double radius;
  final bool isFirst;
  final bool isLast;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final extendTop = isFirst ? 0.0 : radius;
    final extendBottom = isLast ? 0.0 : radius;
    final fullRect = Rect.fromLTWH(
      0,
      -extendTop,
      size.width,
      size.height + extendTop + extendBottom,
    );
    final shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(radius),
      side: BorderSide(color: borderColor, width: borderWidth),
    );
    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.drawPath(shape.getOuterPath(fullRect), fillPaint);
    shape.paint(canvas, fullRect);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GroupedSlicePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.borderColor != borderColor ||
      oldDelegate.borderWidth != borderWidth ||
      oldDelegate.radius != radius ||
      oldDelegate.isFirst != isFirst ||
      oldDelegate.isLast != isLast;
}

// =============================================================================
// GrassBag.hotRepair — Pure Structured Runtime Diagnostics & AI Repair Context
// =============================================================================

/// Severity of a structured hot-repair diagnostic item.
enum MiniAppHotRepairSeverity { error, warning, info }

/// Machine-readable diagnostic category for AI hot-repair routing.
enum MiniAppHotRepairCategory {
  syntax,
  missingSymbol,
  missingApi,
  missingImport,
  domIncompat,
  permissionDenied,
  renderError,
  timeout,
  manifestError,
  runtimeError,
}

/// A single parsed stack / location frame extracted from a runtime or parser error.
@immutable
class MiniAppHotRepairFrame {
  const MiniAppHotRepairFrame({
    this.file,
    this.line,
    this.column,
    this.functionName,
    required this.raw,
  });

  final String? file;
  final int? line;
  final int? column;
  final String? functionName;
  final String raw;

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (file != null) 'file': file,
        if (line != null) 'line': line,
        if (column != null) 'column': column,
        if (functionName != null) 'functionName': functionName,
        'raw': raw,
      };
}

/// Structured runtime/syntax/API diagnostic item for `GrassBag.hotRepair`.
@immutable
class MiniAppHotRepairIssue {
  const MiniAppHotRepairIssue({
    required this.category,
    required this.severity,
    required this.message,
    this.file,
    this.line,
    this.column,
    this.missingSymbol,
    this.stackFrames = const <MiniAppHotRepairFrame>[],
    this.suggestion,
    this.sourceSnippet,
  });

  final MiniAppHotRepairCategory category;
  final MiniAppHotRepairSeverity severity;
  final String message;
  final String? file;
  final int? line;
  final int? column;
  final String? missingSymbol;
  final List<MiniAppHotRepairFrame> stackFrames;
  final String? suggestion;
  final String? sourceSnippet;

  bool get isError => severity == MiniAppHotRepairSeverity.error;

  String get locationLabel {
    if (file == null || file!.isEmpty) {
      if (line != null && column != null) return 'L$line:$column';
      if (line != null) return 'L$line';
      return '';
    }
    if (line != null && column != null) return '$file:$line:$column';
    if (line != null) return '$file:$line';
    return file!;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'category': category.name,
        'severity': severity.name,
        'message': message,
        if (file != null) 'file': file,
        if (line != null) 'line': line,
        if (column != null) 'column': column,
        if (missingSymbol != null) 'missingSymbol': missingSymbol,
        if (stackFrames.isNotEmpty)
          'stackFrames': <Map<String, dynamic>>[
            for (final f in stackFrames) f.toJson(),
          ],
        if (suggestion != null) 'suggestion': suggestion,
        if (sourceSnippet != null) 'sourceSnippet': sourceSnippet,
      };
}

/// Complete structured diagnostic snapshot consumed by `GrassBag.hotRepair`,
/// one-click「AI 修报错」, and transient hot-reload preview.
@immutable
class MiniAppHotRepairSnapshot {
  const MiniAppHotRepairSnapshot({
    required this.appId,
    required this.appName,
    required this.entryFile,
    required this.capturedAtMs,
    required this.healthy,
    required this.issues,
    required this.missingSymbols,
    required this.missingApis,
    required this.affectedFiles,
    required this.suggestedFixes,
    required this.consoleErrors,
    required this.uiOutline,
  });

  final String appId;
  final String appName;
  final String entryFile;
  final int capturedAtMs;
  final bool healthy;
  final List<MiniAppHotRepairIssue> issues;
  final List<String> missingSymbols;
  final List<String> missingApis;
  final List<String> affectedFiles;
  final List<String> suggestedFixes;
  final List<String> consoleErrors;
  final String uiOutline;

  int get errorCount => issues.where((i) => i.isError).length;
  int get warningCount =>
      issues.where((i) => i.severity == MiniAppHotRepairSeverity.warning).length;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'appId': appId,
        'appName': appName,
        'entryFile': entryFile,
        'capturedAtMs': capturedAtMs,
        'healthy': healthy,
        'errorCount': errorCount,
        'warningCount': warningCount,
        'issues': <Map<String, dynamic>>[
          for (final issue in issues) issue.toJson(),
        ],
        'missingSymbols': missingSymbols,
        'missingApis': missingApis,
        'affectedFiles': affectedFiles,
        'suggestedFixes': suggestedFixes,
        'consoleErrors': consoleErrors,
        if (uiOutline.trim().isNotEmpty) 'uiOutline': uiOutline.trim(),
      };

  /// Constructs a concise, high-signal markdown prompt for「AI 修报错」and
  /// automated hot-reload self-healing loops.
  String toAiRepairPrompt({String? userInstruction}) {
    final sb = StringBuffer();
    if (userInstruction != null && userInstruction.trim().isNotEmpty) {
      sb.writeln(userInstruction.trim());
      sb.writeln();
    }
    sb.writeln(
      '### GrassBag.hotRepair 结构化诊断快照（$appName / `$appId` · 入口 `$entryFile`）',
    );
    if (healthy && issues.isEmpty) {
      sb.writeln('- 状态：健康（未发现语法、模块、API 或运行时错误）');
      return sb.toString().trim();
    }
    sb.writeln('- 状态：发现 $errorCount 项错误 / $warningCount 项警告');
    if (affectedFiles.isNotEmpty) {
      sb.writeln('- 涉及文件：${affectedFiles.map((f) => '`$f`').join('、')}');
    }
    if (missingSymbols.isNotEmpty) {
      sb.writeln('- 缺失符号：${missingSymbols.map((s) => '`$s`').join('、')}');
    }
    if (missingApis.isNotEmpty) {
      sb.writeln('- 缺失/不兼容 API：${missingApis.map((s) => '`$s`').join('、')}');
    }

    sb.writeln('\n#### 定位明细');
    for (final issue in issues.take(12)) {
      final loc = issue.locationLabel.isNotEmpty ? ' (${issue.locationLabel})' : '';
      final sym = issue.missingSymbol != null ? ' [符号: `${issue.missingSymbol}`]' : '';
      sb.writeln(
        '- [${issue.severity.name.toUpperCase()} / ${issue.category.name}]$loc$sym ${issue.message}',
      );
      if (issue.suggestion != null && issue.suggestion!.isNotEmpty) {
        sb.writeln('  - 建议修复：${issue.suggestion}');
      }
      if (issue.stackFrames.isNotEmpty) {
        final topFrames = issue.stackFrames
            .take(4)
            .map((f) => f.raw)
            .join(' <- ');
        sb.writeln('  - 调用栈：$topFrames');
      }
      if (issue.sourceSnippet != null && issue.sourceSnippet!.isNotEmpty) {
        sb.writeln('```ts');
        sb.writeln(issue.sourceSnippet!);
        sb.writeln('```');
      }
    }

    if (suggestedFixes.isNotEmpty) {
      sb.writeln('\n#### 兼容修复建议汇总');
      for (final fix in suggestedFixes.take(8)) {
        sb.writeln('- $fix');
      }
    }
    return sb.toString().trim();
  }
}

/// Pure, stateless analyzer that converts raw parser/runtime/console errors
/// into structured [MiniAppHotRepairSnapshot] payloads.
class MiniAppHotRepairDiagnostics {
  const MiniAppHotRepairDiagnostics._();

  static final RegExp _atFrameWithFnRe = RegExp(
    r'at\s+([A-Za-z0-9_$.<>]+)\s+\(([^():\s]+\.[A-Za-z0-9]+):(\d+)(?::(\d+))?\)',
  );
  static final RegExp _atFrameBareRe = RegExp(
    r'at\s+([^():\s]+\.[A-Za-z0-9]+):(\d+)(?::(\d+))?',
  );
  static final RegExp _fileLineColRe = RegExp(
    r'([A-Za-z0-9_./@-]+\.(?:tsx|ts|jsx|js|mjs|cjs|json)):(\d+)(?::(\d+))?',
  );
  static final RegExp _filePrefixRe = RegExp(
    r'^([A-Za-z0-9_./@-]+\.(?:tsx|ts|jsx|js|mjs|cjs|json))(?:\s*[:—-]\s*)',
  );
  static final RegExp _cnLineColRe = RegExp(
    r'第\s*(\d+)\s*行(?:\s*[，,]?\s*第\s*(\d+)\s*列)?',
  );
  static final RegExp _enLineColRe = RegExp(
    r'\bline\s+(\d+)(?:\s*(?:,|col(?:umn)?)\s*(\d+))?',
    caseSensitive: false,
  );

  static final RegExp _refErrRe = RegExp(
    r'(?:ReferenceError:\s*)?([A-Za-z_$][A-Za-z0-9_$.]*)\s+is\s+not\s+defined',
  );
  static final RegExp _cnUndefRe = RegExp(
    r'''(?:未定义(?:的)?(?:变量|标识符|符号)|Cannot find name)\s*["`']?([A-Za-z_$][A-Za-z0-9_$.]*)["`']?''',
  );
  static final RegExp _notFuncRe = RegExp(
    r'([A-Za-z_$][A-Za-z0-9_$.]*)\s+is\s+not\s+a\s+(?:function|constructor)',
  );
  static final RegExp _cannotReadPropRe = RegExp(
    r"Cannot read propert(?:y|ies) of (?:undefined|null) \(reading '([^']+)'\)",
  );
  static final RegExp _missingModuleRe = RegExp(
    r'''(?:Cannot find module|未找到模块|找不到模块|无法解析(?:模块|导入))\s*["'`']([^"'`']+)["'`']''',
  );
  static final RegExp _domApiMsgRe = RegExp(
    r'''(?:DOM API|浏览器 DOM API)\s*["'`']([^"'`']+)["'`']''',
  );
  static final RegExp _htmlTagMsgRe = RegExp(
    r'HTML\s*标签\s*<([a-zA-Z0-9-]+)>',
  );

  /// Extracts structured stack/location frames from an error string.
  static List<MiniAppHotRepairFrame> parseStackFrames(String rawError) {
    final frames = <MiniAppHotRepairFrame>[];
    final seen = <String>{};

    void addFrame(MiniAppHotRepairFrame frame) {
      final key =
          '${frame.file ?? ''}:${frame.line ?? ''}:${frame.column ?? ''}:${frame.functionName ?? ''}';
      if (seen.add(key)) frames.add(frame);
    }

    for (final line in rawError.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final mFn = _atFrameWithFnRe.firstMatch(trimmed);
      if (mFn != null) {
        addFrame(MiniAppHotRepairFrame(
          functionName: mFn.group(1),
          file: mFn.group(2),
          line: int.tryParse(mFn.group(3) ?? ''),
          column: int.tryParse(mFn.group(4) ?? ''),
          raw: trimmed,
        ));
        continue;
      }
      final mBare = _atFrameBareRe.firstMatch(trimmed);
      if (mBare != null) {
        addFrame(MiniAppHotRepairFrame(
          file: mBare.group(1),
          line: int.tryParse(mBare.group(2) ?? ''),
          column: int.tryParse(mBare.group(3) ?? ''),
          raw: trimmed,
        ));
        continue;
      }
      final mFileLoc = _fileLineColRe.firstMatch(trimmed);
      if (mFileLoc != null) {
        addFrame(MiniAppHotRepairFrame(
          file: mFileLoc.group(1),
          line: int.tryParse(mFileLoc.group(2) ?? ''),
          column: int.tryParse(mFileLoc.group(3) ?? ''),
          raw: mFileLoc.group(0)!,
        ));
      }
    }
    return List<MiniAppHotRepairFrame>.unmodifiable(frames);
  }

  /// Identifies the missing symbol, module, or unsupported API name if present.
  static String? extractMissingSymbol(String message) {
    for (final re in <RegExp>[
      _domApiMsgRe,
      _htmlTagMsgRe,
      _missingModuleRe,
      _refErrRe,
      _cnUndefRe,
      _notFuncRe,
      _cannotReadPropRe,
    ]) {
      final m = re.firstMatch(message);
      final sym = m?.group(1)?.trim();
      if (sym != null && sym.isNotEmpty) return sym;
    }
    return null;
  }

  /// Classifies an error message into a [MiniAppHotRepairCategory].
  static MiniAppHotRepairCategory classifyError(
    String message, {
    String? stage,
    String? missingSymbol,
  }) {
    final lower = message.toLowerCase();
    if (lower.contains('dom api') ||
        lower.contains('html 标签') ||
        lower.contains('document.queryselector') ||
        lower.contains('document.getelementbyid') ||
        lower.contains('window.alert')) {
      return MiniAppHotRepairCategory.domIncompat;
    }
    if (lower.contains('script.json') &&
        (lower.contains('json') || lower.contains('manifest') || lower.contains('入口'))) {
      return MiniAppHotRepairCategory.manifestError;
    }
    if (lower.contains('cannot find module') ||
        lower.contains('未找到模块') ||
        lower.contains('找不到模块') ||
        lower.contains('无法解析') ||
        lower.contains('导入路径')) {
      return MiniAppHotRepairCategory.missingImport;
    }
    if (lower.contains('permission') ||
        lower.contains('未授权') ||
        lower.contains('权限被拒绝') ||
        lower.contains('缺少权限')) {
      return MiniAppHotRepairCategory.permissionDenied;
    }
    if (lower.contains('timeout') || lower.contains('超时')) {
      return MiniAppHotRepairCategory.timeout;
    }
    if (lower.contains('未呈现任何视图树') ||
        lower.contains('navigation.present') ||
        lower.contains('渲染结果为空')) {
      return MiniAppHotRepairCategory.renderError;
    }
    if (lower.contains('referenceerror') ||
        lower.contains('is not defined') ||
        lower.contains('cannot find name') ||
        lower.contains('未定义')) {
      return MiniAppHotRepairCategory.missingSymbol;
    }
    if (lower.contains('is not a function') ||
        lower.contains('is not a constructor') ||
        lower.contains('cannot read propert') ||
        lower.contains('unsupported api')) {
      return MiniAppHotRepairCategory.missingApi;
    }
    if (stage == 'syntax' ||
        lower.contains('syntaxerror') ||
        lower.contains('unexpected token') ||
        lower.contains('json 语法错误') ||
        lower.contains('解析失败') ||
        lower.contains('解析错误')) {
      return MiniAppHotRepairCategory.syntax;
    }
    if (missingSymbol != null && missingSymbol.contains('.')) {
      return MiniAppHotRepairCategory.missingApi;
    }
    return MiniAppHotRepairCategory.runtimeError;
  }

  /// Produces an actionable GrassBag / Scripting.app compatibility fix hint.
  static String suggestCompatibilityFix({
    required MiniAppHotRepairCategory category,
    required String message,
    String? missingSymbol,
  }) {
    final lower = message.toLowerCase();
    final symLower = (missingSymbol ?? '').toLowerCase();

    if (symLower == 'window.alert' ||
        symLower == 'alert' ||
        symLower == 'confirm' ||
        symLower == 'prompt') {
      return '请将浏览器弹窗替换为官方 Scripting API：`await Dialog.alert({ message })`、`await Dialog.confirm(...)` 或 `await Dialog.prompt(...)`。';
    }
    if (symLower.startsWith('document.') || lower.contains('dom api')) {
      return '小程序运行在原生 Scripting 引擎中无浏览器 DOM：解析 HTML 请使用 `new DOMParser().parseFromString(html, "text/html")`，UI 渲染请使用 SwiftUI 风格 `<VStack>/<Text>/<Button>` 与 `useState`。';
    }
    if (category == MiniAppHotRepairCategory.domIncompat &&
        missingSymbol != null &&
        !missingSymbol.contains('.')) {
      return '请将 HTML 标签 `<$missingSymbol>` 替换为原生组件（如 `<VStack>`、`<HStack>`、`<Text>`、`<Button>`、`<List>`、`<Image>`）。';
    }
    if (symLower == 'axios' || symLower == 'xmlhttprequest') {
      return '请改用内置全局 `fetch(url, options)`（支持分块流式响应）或 `new EventSource(url)`，并在 `script.json` 中声明 `network` 权限。';
    }
    if (symLower == 'fs' || symLower == 'node:fs') {
      return '请改用沙箱安全 API `FileManager`（根目录位于 `Script.directory`），并声明 `files` 权限。';
    }
    if (symLower.contains('sqlite') || symLower.contains('database')) {
      return '请使用内置关系型 `Database` API（`open` / `execute` / `query` / `transaction`）。';
    }
    if (symLower.contains('localauth') ||
        symLower.contains('calendar') ||
        symLower.contains('reminder') ||
        symLower.contains('contacts') ||
        symLower.contains('vision')) {
      return '请在 `script.json` 的 `permissions` 中声明对应原生通道权限（如 `biometrics`/`calendar`/`contacts`/`media`），并在调用前检查可用性。';
    }
    if (symLower.startsWith('grassbag.')) {
      return '请确认在 `script.json` 中声明了对应 GrassBag Superpowers 权限（如 `ai`/`mcp`/`phoneControl`/`workspace`/`mesh`），并对离线降级结果做空值保护。';
    }

    return switch (category) {
      MiniAppHotRepairCategory.missingImport =>
        '检查相对路径拼写、扩展名（`.ts`/`.tsx`）或 `tsconfig.json` 中的 `paths`（支持 `@/*` 别名）与 `node_modules` 导出配置。',
      MiniAppHotRepairCategory.missingSymbol => missingSymbol != null
          ? '标识符 `$missingSymbol` 未定义：请补充 `import { $missingSymbol } from "scripting"`（或对应本地模块）或在当前作用域声明。'
          : '存在未定义标识符：请检查 `import` 导出名称或变量作用域。',
      MiniAppHotRepairCategory.missingApi => missingSymbol != null
          ? '调用 `$missingSymbol` 失败：请核对官方 Scripting API 签名，或对该可选能力添加存在性判断与安全降级。'
          : '检测到缺失或空对象方法调用：请检查异步返回值判空及 API 方法名。',
      MiniAppHotRepairCategory.permissionDenied =>
        '请在 `script.json` 的 `permissions` 字段补充所需权限，或在运行前调用 `GrassBag.permissions.request(...)` 获取授权。',
      MiniAppHotRepairCategory.renderError =>
        '入口文件须调用 `Navigation.present(<App />)` 或提供 `export default function App()` 返回有效 JSX 视图树。',
      MiniAppHotRepairCategory.timeout =>
        '检测到执行超时：请检查是否存在死循环、未结束的 `while` 或永远不会 resolve 的顶层 `await`。',
      MiniAppHotRepairCategory.manifestError =>
        '请检查 `script.json` 是否为合法 JSON 对象，且 `entry` 指向存在的 `.tsx`/`.ts` 入口文件。',
      MiniAppHotRepairCategory.syntax =>
        '请检查报错行附近的 TypeScript/JSX 括号配对、标签闭合或表达式语法。',
      MiniAppHotRepairCategory.domIncompat =>
        '请移除浏览器 DOM 依赖，改用 Scripting 原生 SwiftUI 组件与宿主 API。',
      MiniAppHotRepairCategory.runtimeError =>
        '请根据出错文件、行号与调用栈检查空值引用、类型转换或异步异常处理。',
    };
  }

  /// Extracts a numbered source snippet around [line] (1-based) for AI context.
  static String? extractSourceSnippet(
    String? source,
    int? line, {
    int radius = 2,
  }) {
    if (source == null || source.isEmpty || line == null || line <= 0) {
      return null;
    }
    final lines = source.split('\n');
    if (line > lines.length) return null;
    final start = math.max(1, line - radius);
    final end = math.min(lines.length, line + radius);
    final sb = StringBuffer();
    for (var i = start; i <= end; i++) {
      final marker = i == line ? '>' : ' ';
      sb.writeln('$marker ${i.toString().padLeft(4)} | ${lines[i - 1]}');
    }
    return sb.toString().trimRight();
  }

  /// Parses a single error string into a structured [MiniAppHotRepairIssue].
  static MiniAppHotRepairIssue diagnoseError(
    String rawMessage, {
    String? defaultFile,
    String? stage,
    MiniAppHotRepairSeverity severity = MiniAppHotRepairSeverity.error,
    Map<String, String> files = const <String, String>{},
    int? explicitLine,
    int? explicitColumn,
  }) {
    final trimmed = rawMessage.trim();
    final frames = parseStackFrames(trimmed);

    String? file = defaultFile;
    int? line = explicitLine;
    int? column = explicitColumn;

    if (frames.isNotEmpty) {
      final first = frames.first;
      if (first.file != null && first.file!.isNotEmpty) file = first.file;
      line ??= first.line;
      column ??= first.column;
    }
    if (file == null || file.isEmpty) {
      final prefixMatch = _filePrefixRe.firstMatch(trimmed);
      if (prefixMatch != null) file = prefixMatch.group(1);
    }
    if (line == null) {
      final cnMatch = _cnLineColRe.firstMatch(trimmed);
      if (cnMatch != null) {
        line = int.tryParse(cnMatch.group(1) ?? '');
        column ??= int.tryParse(cnMatch.group(2) ?? '');
      } else {
        final enMatch = _enLineColRe.firstMatch(trimmed);
        if (enMatch != null) {
          line = int.tryParse(enMatch.group(1) ?? '');
          column ??= int.tryParse(enMatch.group(2) ?? '');
        }
      }
    }

    final missingSymbol = extractMissingSymbol(trimmed);
    final category = classifyError(
      trimmed,
      stage: stage,
      missingSymbol: missingSymbol,
    );
    final suggestion = suggestCompatibilityFix(
      category: category,
      message: trimmed,
      missingSymbol: missingSymbol,
    );
    final snippet = file != null ? extractSourceSnippet(files[file], line) : null;

    return MiniAppHotRepairIssue(
      category: category,
      severity: severity,
      message: trimmed.split('\n').first.trim(),
      file: file,
      line: line,
      column: column,
      missingSymbol: missingSymbol,
      stackFrames: frames,
      suggestion: suggestion,
      sourceSnippet: snippet,
    );
  }

  /// Builds a complete [MiniAppHotRepairSnapshot] from collected errors and
  /// optional check metadata.
  static MiniAppHotRepairSnapshot analyze({
    required String appId,
    required String appName,
    required String entryFile,
    Map<String, String> files = const <String, String>{},
    List<String> syntaxErrors = const <String>[],
    List<String> runtimeErrors = const <String>[],
    List<String> consoleErrors = const <String>[],
    List<Map<String, dynamic>> checkMaps = const <Map<String, dynamic>>[],
    String uiOutline = '',
    int? capturedAtMs,
  }) {
    final issues = <MiniAppHotRepairIssue>[];
    final dedupeKeys = <String>{};

    void addIssue(MiniAppHotRepairIssue issue) {
      final key =
          '${issue.category.name}|${issue.file ?? ''}|${issue.line ?? ''}|${issue.message}';
      if (dedupeKeys.add(key)) {
        issues.add(issue);
      }
    }

    for (final raw in syntaxErrors) {
      if (raw.trim().isEmpty) continue;
      addIssue(diagnoseError(
        raw,
        defaultFile: entryFile,
        stage: 'syntax',
        files: files,
      ));
    }
    for (final raw in runtimeErrors) {
      if (raw.trim().isEmpty) continue;
      addIssue(diagnoseError(
        raw,
        defaultFile: entryFile,
        stage: 'runtime',
        files: files,
      ));
    }
    for (final raw in consoleErrors) {
      if (raw.trim().isEmpty) continue;
      addIssue(diagnoseError(
        raw,
        defaultFile: entryFile,
        stage: 'runtime',
        files: files,
      ));
    }
    for (final check in checkMaps) {
      final status = check['status']?.toString() ?? '';
      if (status != 'fail' && status != 'warn') continue;
      final detail = check['detail']?.toString().trim() ?? '';
      if (detail.isEmpty) continue;
      addIssue(diagnoseError(
        detail,
        defaultFile: check['file']?.toString() ?? entryFile,
        stage: check['stage']?.toString(),
        severity: status == 'fail'
            ? MiniAppHotRepairSeverity.error
            : MiniAppHotRepairSeverity.warning,
        files: files,
        explicitLine: check['line'] is int ? check['line'] as int : null,
        explicitColumn: check['column'] is int ? check['column'] as int : null,
      ));
    }

    final missingSymbols = <String>[];
    final missingApis = <String>[];
    final affectedFiles = <String>[];
    final suggestedFixes = <String>[];

    for (final issue in issues) {
      if (issue.file != null &&
          issue.file!.isNotEmpty &&
          !affectedFiles.contains(issue.file)) {
        affectedFiles.add(issue.file!);
      }
      final sym = issue.missingSymbol;
      if (sym != null && sym.isNotEmpty) {
        if (issue.category == MiniAppHotRepairCategory.missingSymbol) {
          if (!missingSymbols.contains(sym)) missingSymbols.add(sym);
        } else if (issue.category == MiniAppHotRepairCategory.missingApi ||
            issue.category == MiniAppHotRepairCategory.domIncompat ||
            issue.category == MiniAppHotRepairCategory.missingImport) {
          if (!missingApis.contains(sym)) missingApis.add(sym);
        }
      }
      final fix = issue.suggestion;
      if (fix != null && fix.isNotEmpty && !suggestedFixes.contains(fix)) {
        suggestedFixes.add(fix);
      }
    }

    final healthy = !issues.any((i) => i.isError);
    return MiniAppHotRepairSnapshot(
      appId: appId,
      appName: appName,
      entryFile: entryFile,
      capturedAtMs: capturedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      healthy: healthy,
      issues: List<MiniAppHotRepairIssue>.unmodifiable(issues),
      missingSymbols: List<String>.unmodifiable(missingSymbols),
      missingApis: List<String>.unmodifiable(missingApis),
      affectedFiles: List<String>.unmodifiable(affectedFiles),
      suggestedFixes: List<String>.unmodifiable(suggestedFixes),
      consoleErrors: List<String>.unmodifiable(consoleErrors),
      uiOutline: uiOutline,
    );
  }
}
