import 'dart:ui' show ImageFilter;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_viewport.dart';
import 'mini_app_source_changes.dart';

/// Local, read-only child of the current review. It has no save callback,
/// runtime, app state or permission services of its own.
class MiniAppChangesPage extends StatefulWidget {
  const MiniAppChangesPage(
      {super.key, required this.path, this.before, this.after});

  final String path;
  final String? before;
  final String? after;

  @override
  State<MiniAppChangesPage> createState() => _MiniAppChangesPageState();
}

class _MiniAppChangesPageState extends State<MiniAppChangesPage> {
  late final _changes = MiniAppSourceChanges(widget.before, widget.after);
  late bool _source = _changes.hunkCount == 0;
  int _hunk = 0;
  late int _page = _changes.firstChangedPage;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final effectiveSolid = tier == GrassBagGlassTier.solid || highContrast;
    final metrics = GbViewportMetrics.of(context);
    final index = _source ? _page : _hunk;
    final count = _source ? _changes.pageCount : _changes.hunkCount;
    final unit = _source ? '页' : '处';
    final rows = _source ? const <MiniAppSourceRow>[] : _changes.hunk(_hunk);
    void jump(int to) => setState(() {
          if (_source) {
            _page = to;
          } else {
            _hunk = to;
          }
        });
    final trailing = _changes.hunkCount > 0
        ? GrassBagGlassCircleButton(
            tooltip: _source ? '只看改动' : '查看完整文件',
            icon: _source
                ? CupertinoIcons.arrow_left_right
                : CupertinoIcons.doc_text,
            tier: tier,
            useOwnLayer: false,
            onTap: () => setState(() => _source = !_source),
          )
        : null;

    final bottomPadding = (count > 1 ? 92.0 : 28.0) + metrics.bottomSafeInset;
    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, progress) => Stack(
            children: [
              Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: ListView.builder(
                    key: ValueKey((_source, index)),
                    primary: false,
                    padding: EdgeInsets.fromLTRB(
                      14 + metrics.viewPadding.left,
                      metrics.contentTopClearance,
                      14 + metrics.viewPadding.right,
                      bottomPadding,
                    ),
                    itemCount: _source ? 3 : (rows.isEmpty ? 1 : 2),
                    itemBuilder: (ctx, i) {
                      if (i == 0) {
                        return _heading(t, highContrast: highContrast);
                      }
                      if (_source) {
                        final old = i == 1;
                        final part = _changes.page(
                            old ? widget.before : widget.after, index);
                        if (part == null) return const SizedBox.shrink();
                        return _sourcePage(
                          t,
                          part,
                          old,
                          effectiveSolid: effectiveSolid,
                          highContrast: highContrast,
                        );
                      }
                      return _hunkCard(
                        ctx,
                        t,
                        rows,
                        effectiveSolid: effectiveSolid,
                      );
                    },
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: widget.path,
                  tier: tier,
                  trailing: trailing,
                  scrollProgressListenable: progress,
                  onBack: () => Navigator.of(context).maybePop(),
                ),
              ),
              if (count > 1)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: GrassBagScrollEdgeMist(
                    tier: tier,
                    topPad: metrics.bottomSafeInset,
                    bottomEdge: true,
                    extraHeight: 28,
                    scrollProgress: 0.88,
                  ),
                ),
              if (count > 1)
                Positioned(
                  left: 14 + metrics.viewPadding.left,
                  right: 14 + metrics.viewPadding.right,
                  bottom: metrics.bottomSafeInset + 14,
                  child: Center(
                    child: _PaginationCapsule(
                      index: index,
                      count: count,
                      unit: unit,
                      onPrev: index == 0 ? null : () => jump(index - 1),
                      onNext:
                          index == count - 1 ? null : () => jump(index + 1),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _heading(GrassBagTokens t, {required bool highContrast}) {
    final kind = widget.before == null
        ? '新增文件'
        : widget.after == null
            ? '删除文件'
            : '修改文件';
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(_source ? '文件内容' : '逐行对比',
            style: TextStyle(
                color: t.text,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.35,
                fontSize: 25)),
        const SizedBox(height: 6),
        Text('$kind  ·  只读，尚未保存',
            style: TextStyle(color: t.text2, fontSize: 14)),
        if (!_source) ...[
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 6, children: [
            if (_changes.removed > 0)
              _badge(t, '− 移除 ${_changes.removed} 行', true,
                  highContrast: highContrast),
            if (_changes.added > 0)
              _badge(t, '+ 新增 ${_changes.added} 行', false,
                  highContrast: highContrast),
          ]),
        ] else if (_changes.pageCount > 1) ...[
          const SizedBox(height: 8),
          Text('分段显示完整文本，首次差异在第 ${_changes.firstChangedPage + 1} 页。',
              style: TextStyle(color: t.text2, height: 1.4)),
        ],
      ]),
    );
  }

  Widget _badge(
    GrassBagTokens t,
    String label,
    bool old, {
    bool highContrast = false,
  }) =>
      DecoratedBox(
        decoration: ShapeDecoration(
          color: old ? t.errSoft : t.okSoft,
          shape: StadiumBorder(
            side: highContrast
                ? BorderSide(
                    color: (old ? t.err : t.ok).withValues(alpha: 0.80),
                    width: 1.0,
                  )
                : BorderSide.none,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 11),
          child: Text(
            label,
            style: TextStyle(
              color: t.text,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      );

  TextStyle _code(GrassBagTokens t) => TextStyle(
        color: t.text,
        fontFamily: 'monospace',
        fontFamilyFallback: const [
          'PingFang SC',
          'Hiragino Sans GB',
          'Noto Sans CJK SC',
        ],
        fontSize: 13,
        height: 1.55,
      );

  Widget _sourcePage(
    GrassBagTokens t,
    String code,
    bool old, {
    required bool effectiveSolid,
    required bool highContrast,
  }) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: GrassBagFresnelGlassSurface(
          borderRadius: 20,
          clipBehavior: Clip.antiAlias,
          paintTopSheen: false,
          tintColor: effectiveSolid ? t.cardSolid : null,
          padding: const EdgeInsets.all(16),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _badge(t, old ? '原版' : '新版', old, highContrast: highContrast),
            const SizedBox(height: 12),
            SelectableText(code.isEmpty ? '（空文件）' : code,
                contextMenuBuilder: buildGrassBagEditableContextMenu,
                style: _code(t), textDirection: TextDirection.ltr),
          ]),
        ),
      );

  Widget _hunkCard(
    BuildContext context,
    GrassBagTokens t,
    List<MiniAppSourceRow> rows, {
    required bool effectiveSolid,
  }) =>
      GrassBagFresnelGlassSurface(
        borderRadius: 20,
        clipBehavior: Clip.antiAlias,
        paintTopSheen: false,
        tintColor: effectiveSolid ? t.cardSolid : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < rows.length; i++) _line(context, t, rows, i),
          ],
        ),
      );

  String _visible(String text) => text.isEmpty
      ? '（空行）'
      : text.replaceAll('\r', '␍').replaceAll('\t', '⇥   ');

  // Pair only isolated 1:1 replacements. Never imply a character match
  // between unrelated lines or split a family emoji / combining mark.
  TextSpan _highlight(
      String text, List<MiniAppSourceRow> rows, int i, Color tint) {
    final a = rows[i].newLine == null ? i : i - 1;
    final b = a + 1;
    if (a < 0 ||
        b >= rows.length ||
        rows[a].newLine != null ||
        rows[b].oldLine != null ||
        (a > 0 && rows[a - 1].newLine == null) ||
        (b + 1 < rows.length && rows[b + 1].oldLine == null)) {
      return TextSpan(text: text);
    }
    final other = _visible(rows[i == a ? b : a].text).characters.toList();
    final chars = text.characters.toList();
    var left = 0, end = chars.length, j = other.length;
    while (left < end && left < j && chars[left] == other[left]) {
      left++;
    }
    while (end > left && j > left && chars[end - 1] == other[j - 1]) {
      end--;
      j--;
    }
    return TextSpan(children: [
      TextSpan(text: chars.take(left).join()),
      TextSpan(
          text: chars.getRange(left, end).join(),
          style: TextStyle(
              fontWeight: FontWeight.bold,
              backgroundColor: tint.withValues(alpha: .24))),
      TextSpan(text: chars.skip(end).join()),
    ]);
  }

  Widget _line(BuildContext context, GrassBagTokens t,
      List<MiniAppSourceRow> rows, int index) {
    final row = rows[index];
    final old = row.newLine == null;
    final add = row.oldLine == null;
    final label = old
        ? '原版'
        : add
            ? '新版'
            : '上下文';
    final sign = old
        ? '−'
        : add
            ? '+'
            : ' ';
    final num = row.newLine ?? row.oldLine;
    final content = _visible(row.text);
    final rowTint = old
        ? t.errSoft
        : add
            ? t.okSoft
            : Colors.transparent;
    return ColoredBox(
      color: rowTint,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          10,
          index == 0 ? 12 : 9,
          12,
          index == rows.length - 1 ? 12 : 9,
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          ExcludeSemantics(
            child: SizedBox(
              width: MediaQuery.textScalerOf(context).scale(12) * 4.5,
              child: Text('$sign$num',
                  textAlign: TextAlign.end,
                  style: TextStyle(
                      color: old
                          ? t.err
                          : add
                              ? t.ok
                              : t.text2,
                      fontSize: 12,
                      height: 1.65,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600)),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: SelectableText.rich(
              old || add
                  ? _highlight(content, rows, index, old ? t.err : t.ok)
                  : TextSpan(text: content),
              textDirection: TextDirection.ltr,
              semanticsLabel: '$label 第$num行，$content',
              contextMenuBuilder: buildGrassBagEditableContextMenu,
              style: _code(t),
            ),
          ),
        ]),
      ),
    );
  }
}

class _PaginationCapsule extends StatelessWidget {
  const _PaginationCapsule({
    required this.index,
    required this.count,
    required this.unit,
    required this.onPrev,
    required this.onNext,
  });

  final int index;
  final int count;
  final String unit;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final effectiveSolid = tier == GrassBagGlassTier.solid || highContrast;
    final isLiquid = tier == GrassBagGlassTier.liquid && !effectiveSolid;
    final capsuleTint = effectiveSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.06 : 0.04)!
                .withValues(alpha: isLiquid ? 0.54 : 0.80)
            : Colors.white.withValues(alpha: isLiquid ? 0.58 : 0.82));
    final capsule = GrassBagFresnelGlassSurface(
      isPill: true,
      elevated: !t.isDark && !effectiveSolid,
      paintTopSheen: false,
      tintColor: capsuleTint,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PaginationStepButton(
            tooltip: '上一$unit',
            icon: CupertinoIcons.chevron_left,
            onTap: onPrev,
          ),
          Flexible(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  '第 ${index + 1} / $count $unit',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: t.text,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
          _PaginationStepButton(
            tooltip: '下一$unit',
            icon: CupertinoIcons.chevron_right,
            onTap: onNext,
          ),
        ],
      ),
    );
    if (effectiveSolid) return capsule;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: ClipPath(
            clipper: const ShapeBorderClipper(shape: StadiumBorder()),
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: isLiquid ? 20 : 14,
                sigmaY: isLiquid ? 20 : 14,
                tileMode: TileMode.clamp,
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
        capsule,
      ],
    );
  }
}

class _PaginationStepButton extends StatelessWidget {
  const _PaginationStepButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = onTap != null;
    final button = Semantics(
      button: true,
      enabled: enabled,
      label: tooltip,
      child: GrassBagSpringTap(
        enabled: enabled,
        isCircle: true,
        pressedScale: 0.90,
        haptic: enabled,
        minHitWidth: 44,
        minHitHeight: 44,
        onTap: onTap ?? () {},
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: enabled ? t.fill1 : Colors.transparent,
            shape: const CircleBorder(),
          ),
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(
              icon,
              size: 18,
              color: enabled ? t.text : t.text3,
            ),
          ),
        ),
      ),
    );
    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: button,
    );
  }
}
