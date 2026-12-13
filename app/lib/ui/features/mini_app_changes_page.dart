import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../theme/grassbag_theme.dart';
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
    return Scaffold(
      backgroundColor: t.bgGrouped,
      appBar: AppBar(
        backgroundColor: t.bgGrouped,
        foregroundColor: t.text,
        scrolledUnderElevation: 0,
        title: Tooltip(
            message: widget.path,
            child: Text(widget.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 17, fontWeight: FontWeight.w600))),
        centerTitle: true,
        actions: [
          if (_changes.hunkCount > 0)
            IconButton(
              tooltip: _source ? '只看改动' : '查看完整文件',
              icon: Icon(_source
                  ? CupertinoIcons.arrow_left_right
                  : CupertinoIcons.doc_text),
              onPressed: () => setState(() => _source = !_source),
            )
        ],
      ),
      body: SafeArea(
        top: false,
        child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Column(children: [
                Expanded(
                    child: ListView.builder(
                  key: ValueKey((_source, index)),
                  primary: false,
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 18),
                  itemCount: 1 + (_source ? 2 : rows.length),
                  itemBuilder: (ctx, i) {
                    if (i == 0) return _heading(t);
                    if (_source) {
                      final old = i == 1;
                      final part = _changes.page(
                          old ? widget.before : widget.after, index);
                      if (part == null) return const SizedBox.shrink();
                      return _sourcePage(t, part, old);
                    }
                    return _line(ctx, t, rows, i - 1);
                  },
                )),
                if (count > 1)
                  DecoratedBox(
                    decoration: BoxDecoration(
                        border: Border(top: BorderSide(color: t.sep))),
                    child: Row(children: [
                      IconButton(
                        tooltip: '上一$unit',
                        onPressed: index == 0 ? null : () => jump(index - 1),
                        icon: const Icon(CupertinoIcons.chevron_left),
                      ),
                      Expanded(
                          child: Semantics(
                        liveRegion: true,
                        child: Text('第 ${index + 1} / $count $unit',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: t.text, fontWeight: FontWeight.w600)),
                      )),
                      IconButton(
                        tooltip: '下一$unit',
                        onPressed:
                            index == count - 1 ? null : () => jump(index + 1),
                        icon: const Icon(CupertinoIcons.chevron_right),
                      ),
                    ]),
                  )
              ]),
            )),
      ),
    );
  }

  Widget _heading(GrassBagTokens t) {
    final kind = widget.before == null
        ? '新增文件'
        : widget.after == null
            ? '删除文件'
            : '修改文件';
    return Padding(
      padding: const EdgeInsets.fromLTRB(5, 2, 5, 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(_source ? '文件内容' : '逐行对比',
            style: TextStyle(
                color: t.text, fontWeight: FontWeight.bold, fontSize: 23)),
        const SizedBox(height: 6),
        Text('$kind  ·  只读，尚未保存',
            style: TextStyle(color: t.text2, fontSize: 14)),
        if (!_source) ...[
          const SizedBox(height: 14),
          Wrap(spacing: 10, runSpacing: 6, children: [
            if (_changes.removed > 0)
              _badge(t, '− 移除 ${_changes.removed} 行', true),
            if (_changes.added > 0)
              _badge(t, '+ 新增 ${_changes.added} 行', false),
          ]),
        ] else if (_changes.pageCount > 1) ...[
          const SizedBox(height: 8),
          Text('分段显示完整文本，首次差异在第 ${_changes.firstChangedPage + 1} 页。',
              style: TextStyle(color: t.text2, height: 1.4)),
        ],
      ]),
    );
  }

  Widget _badge(GrassBagTokens t, String label, bool old) => DecoratedBox(
        decoration: BoxDecoration(
            color: old ? t.errSoft : t.okSoft,
            borderRadius: BorderRadius.circular(9)),
        child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
            child: Text(label,
                style: TextStyle(
                    color: t.text, fontSize: 13, fontWeight: FontWeight.w600))),
      );

  TextStyle _code(GrassBagTokens t) => TextStyle(
        color: t.text,
        fontFamily: 'monospace',
        fontSize: 13,
        height: 1.55,
      );

  Widget _sourcePage(GrassBagTokens t, String code, bool old) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: t.cardSolid, borderRadius: BorderRadius.circular(15)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _badge(t, old ? '原版' : '新版', old),
          const SizedBox(height: 10),
          SelectableText(code.isEmpty ? '（空文件）' : code,
              style: _code(t), textDirection: TextDirection.ltr)
        ]),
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
    final first = index == 0, last = index == rows.length - 1;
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
    const corner = Radius.circular(14);
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 10),
      decoration: BoxDecoration(
        color: old
            ? t.errSoft
            : add
                ? t.okSoft
                : t.cardSolid,
        borderRadius: BorderRadius.vertical(
            top: first ? corner : Radius.zero,
            bottom: last ? corner : Radius.zero),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ExcludeSemantics(
            child: SizedBox(
          width: MediaQuery.textScalerOf(context).scale(12) * 4.5,
          child: Text('$sign$num',
              textAlign: TextAlign.end,
              style: TextStyle(
                  color: t.text2,
                  fontSize: 12,
                  height: 1.65,
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600)),
        )),
        const SizedBox(width: 12),
        Expanded(
            child: SelectableText.rich(
                old || add
                    ? _highlight(content, rows, index, old ? t.err : t.ok)
                    : TextSpan(text: content),
                textDirection: TextDirection.ltr,
                semanticsLabel: '$label 第$num行，$content',
                style: _code(t))),
      ]),
    );
  }
}
