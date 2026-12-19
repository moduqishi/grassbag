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
