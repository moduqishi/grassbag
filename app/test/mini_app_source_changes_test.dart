import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/mini_app_changes_page.dart';
import 'package:grassbag/ui/features/mini_app_source_changes.dart';

void main() {
  test(
      'small edits far below the legacy preview keep context, line numbers and separate hunks',
      () {
    final lines = List.generate(205, (i) => 'line $i · 每日专注记录 每日专注记录');
    final after = List.of(lines)
      ..[182] = '4 → 6'
      ..removeAt(198);
    final diff = MiniAppSourceChanges(lines.join('\n'), after.join('\n'));
    expect(lines.take(182).join('\n').length, greaterThan(4096));
    expect(diff.hunkCount, 2);
    expect((diff.added, diff.removed), (1, 2));
    final first = diff.hunk(0);
    expect(first.map((r) => r.oldLine), [181, 182, 183, null, 184, 185]);
    expect(first[3], (oldLine: null, newLine: 183, text: '4 → 6'));
    expect(diff.hunk(1)[2], (oldLine: 199, newLine: null, text: lines[198]));
    expect(diff.hunk(1)[3].newLine, 199);
  });

  test('new, deleted, empty, CRLF, tabs, and trailing newline are not hidden',
      () {
    expect(MiniAppSourceChanges(null, 'index').hunk(0).single.newLine, 1);
    expect(MiniAppSourceChanges('index', null).hunk(0).single.oldLine, 1);
    final empty = MiniAppSourceChanges('', null);
    expect(empty.page(empty.before, 0), '');
    expect(empty.page(empty.after, 0), null);
    expect(MiniAppSourceChanges('a', 'a\n').added, 1);
    final diff = MiniAppSourceChanges('x\r\n\tfoo', 'x\nfoo');
    expect(diff.removed, 2);
    expect(diff.added, 2);
    expect(diff.hunk(0).map((r) => r.text), ['x\r', '\tfoo', 'x', 'foo']);
  });

  test('random repeated lines can be reconstructed from every disclosed change',
      () {
    final random = Random(11);
    for (var run = 0; run < 130; run++) {
      List<String> sample() =>
          List.generate(1 + random.nextInt(50), (_) => 'v${random.nextInt(4)}');
      final old = sample(), next = sample();
      final diff = MiniAppSourceChanges(old.join('\n'), next.join('\n'));
      final rows = [for (var i = 0; i < diff.hunkCount; i++) ...diff.hunk(i)];
      final removed =
          rows.where((r) => r.newLine == null).map((r) => r.oldLine!).toSet();
      final inserted =
          rows.where((r) => r.oldLine == null).map((r) => r.newLine!).toSet();
      expect((removed.length, inserted.length), (diff.removed, diff.added));
      for (final r in rows) {
        if (r.oldLine != null) expect(old[r.oldLine! - 1], r.text);
        if (r.newLine != null) expect(next[r.newLine! - 1], r.text);
      }
      expect([
        for (var i = 0; i < old.length; i++)
          if (!removed.contains(i + 1)) old[i]
      ], [
        for (var j = 0; j < next.length; j++)
          if (!inserted.contains(j + 1)) next[j]
      ]);
    }
  });

  test(
      'oversized input, long single lines and emoji round trip without a split surrogate',
      () {
    final text = ('x' * 511 + '🙂') * 840;
    final next = '$text🌱';
    final diff = MiniAppSourceChanges(text, next);
    expect(diff.hunkCount, 0);
    expect(diff.page(next, diff.firstChangedPage), contains('🌱'));
    final rebuilt = StringBuffer();
    for (var i = 0; i < diff.pageCount; i++) {
      final page = diff.page(next, i)!;
      expect(utf8.decode(utf8.encode(page)), page);
      rebuilt.write(page);
    }
    expect(rebuilt.toString() == next, true);
    expect(MiniAppSourceChanges('a\n' * 10000, 'b\n' * 10000).hunkCount, 0);
    expect(MiniAppSourceChanges('a\n' * 800, 'b\n' * 900).hunkCount, 0);
    expect(MiniAppSourceChanges('a' * 769, 'b').hunkCount, 0);
  });

  test('opaque resources are never decoded and cannot hide newly supplied code',
      () {
    const old = 'data:image/png;base64,FAKE_CONTENT';
    const code = 'export default function App(){}';
    final diff = MiniAppSourceChanges(old, code);
    expect(diff.hunkCount, 0);
    expect(diff.page(old, 0), contains('未解析'));
    expect(diff.page(old, 0), isNot(contains('FAKE_CONTENT')));
    expect(diff.page(code, 0), code);
    expect(MiniAppSourceChanges('data: 4', 'data: 5').hunkCount, 1);
  });

  testWidgets(
      'dark narrow view supports hunk navigation and full source switching',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final old = List.generate(35, (i) => 'note:$i')
      ..[4] = '目标 👨‍👦'
      ..[25] = '旧文';
    final next = List.of(old)
      ..[4] = '目标 👩‍👧'
      ..[25] = '新文';
    await tester.pumpWidget(MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark)
            .toMaterialTheme(),
        home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.8)),
            child: MiniAppChangesPage(
                path: 'src/非常长的文件名/notes.tsx',
                before: old.join('\n'),
                after: next.join('\n')))));
    await tester.pumpAndSettle();
    expect(find.text('第 1 / 2 处'), findsOneWidget);
    expect(find.text('目标 👩‍👧', findRichText: true), findsWidgets);
    await tester.tap(find.byTooltip('下一处'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 2 处'), findsOneWidget);
    expect(find.text('新文', findRichText: true), findsWidgets);
    await tester.tap(find.byTooltip('查看完整文件'));
    await tester.pumpAndSettle();
    expect(find.text('原版'), findsOneWidget);
    await tester.tap(find.byTooltip('只看改动'));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 2 处'), findsOneWidget);
    await tester.tap(find.byTooltip('上一处'));
    await tester.pumpAndSettle();
    expect(find.text('第 1 / 2 处'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('source fallback opens at the changed tail and pages both ways',
      (tester) async {
    final header = '保留' * 2053;
    await tester.pumpWidget(MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
          .toMaterialTheme(),
      home: MiniAppChangesPage(
          path: 'notes.txt', before: '$header-旧', after: '$header-新'),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('-旧'), findsOneWidget);
    expect(find.textContaining('-新'), findsOneWidget);
    expect(find.text('第 9 / 9 页'), findsOneWidget);
    expect(find.text('逐行对比'), findsNothing);
    await tester.tap(find.byTooltip('上一页'));
    await tester.pumpAndSettle();
    expect(find.text('第 8 / 9 页'), findsOneWidget);
    await tester.tap(find.byTooltip('下一页'));
    await tester.pumpAndSettle();
    expect(find.textContaining('-新'), findsOneWidget);
    expect(tester.takeException(), isNull);
  },
      variant: TargetPlatformVariant(
          <TargetPlatform>{TargetPlatform.android, TargetPlatform.iOS}));
}
