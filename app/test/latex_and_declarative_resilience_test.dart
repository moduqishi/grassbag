import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/latex_math_view.dart';
import 'package:grassbag/ui_adapter/declarative_surface.dart';
import 'package:grassbag/ui_adapter/surface_tree.dart';
import 'package:grassbag/ui_adapter/ui_expression.dart';
import 'package:grassbag/ui_adapter/ui_protocol.dart';

Widget _wrapLatex(Widget child) {
  return MaterialApp(
    theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: child,
      ),
    ),
  );
}

String _nestedCommand(String prefix, String core, String suffix, int depth) {
  final sb = StringBuffer();
  for (var i = 0; i < depth; i++) {
    sb.write(prefix);
  }
  sb.write(core);
  for (var i = 0; i < depth; i++) {
    sb.write(suffix);
  }
  return sb.toString();
}

String _buildCompactMatrix(int rows, int cols) {
  final row = List<String>.filled(cols, '1').join('&');
  final body = List<String>.filled(rows, row).join(r'\\');
  return '\\begin{pmatrix}$body\\end{pmatrix}';
}

void main() {
  setUp(() {
    clearLatexAstCacheForTest();
  });

  tearDown(() {
    clearLatexAstCacheForTest();
  });

  group('GrassBagLatexMath stack-overflow, OOM & cache resilience', () {
    testWidgets('500-deep nested \\mathbf, \\frac, \\sqrt[, \\hat, and x^x^ render safely without StackOverflowError',
        (tester) async {
      final adversarialCases = <String, String>{
        'nested_mathbf_500': _nestedCommand(r'\mathbf{', 'x', '}', 500),
        'nested_bm_500': _nestedCommand(r'\bm{', r'\alpha', '}', 500),
        'unbraced_frac_500': '${List<String>.filled(500, r'\frac').join()}12',
        'nested_sqrt_index_500': _nestedCommand(r'\sqrt[', 'n', ']{2}', 500),
        'unbraced_hat_500': '${List<String>.filled(500, r'\hat').join()}x',
        'chained_superscript_500': 'x${List<String>.filled(500, '^x').join()}',
        'braced_superscript_500': _nestedCommand('x^{', 'x', '}', 500),
        'unbraced_overset_500': '${List<String>.filled(500, r'\overset').join()}ab',
      };

      for (final entry in adversarialCases.entries) {
        final sw = Stopwatch()..start();
        // Also exercise prefersBaselineAlignment (_containsTall2dNode recursion guard).
        expect(
          () => GrassBagLatexMath.prefersBaselineAlignment(entry.value),
          returnsNormally,
          reason: '${entry.key} prefersBaselineAlignment should not throw',
        );

        await tester.pumpWidget(
          _wrapLatex(
            GrassBagLatexMath(
              key: ValueKey<String>(entry.key),
              latex: entry.value,
              isDisplay: true,
            ),
          ),
        );
        await tester.pump();
        sw.stop();

        expect(
          tester.takeException(),
          isNull,
          reason: '${entry.key} should render without throwing exceptions',
        );
        expect(
          find.byType(GrassBagLatexMath),
          findsOneWidget,
          reason: '${entry.key} widget should mount',
        );
        expect(
          sw.elapsedMilliseconds,
          lessThan(3000),
          reason: '${entry.key} should finish quickly without exponential blowup',
        );
      }
    });

    testWidgets('60x40 oversized pmatrix safely truncates rows & cols with ellipsis indicators',
        (tester) async {
      final matrix60x40 = _buildCompactMatrix(60, 40);
      // Verify it stays under the 8192-char raw input guard so _parseEnvironment + _buildMatrix are exercised.
      expect(matrix60x40.length, lessThan(8192));

      final sw = Stopwatch()..start();
      await tester.pumpWidget(
        _wrapLatex(
          GrassBagLatexMath(
            latex: matrix60x40,
            isDisplay: true,
          ),
        ),
      );
      await tester.pump();
      sw.stop();

      expect(tester.takeException(), isNull);
      expect(sw.elapsedMilliseconds, lessThan(3000));

      final tableFinder = find.byType(Table);
      expect(tableFinder, findsOneWidget);
      final table = tester.widget<Table>(tableFinder);
      // 32 visible rows + 1 ellipsis row = 33 rows; 24 visible cols + 1 ellipsis col = 25 cols.
      expect(table.children.length, 33);
      for (final row in table.children) {
        expect(row.children.length, 25);
      }
      expect(find.text('⋯'), findsWidgets);
      expect(find.text('⋮'), findsOneWidget);
      expect(find.text('⋱'), findsOneWidget);
    });

    testWidgets('row-only and col-only oversized matrices truncate independently without Table column mismatch',
        (tester) async {
      final tallMatrix = _buildCompactMatrix(40, 2);
      await tester.pumpWidget(
        _wrapLatex(GrassBagLatexMath(latex: tallMatrix, isDisplay: true)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final tallTable = tester.widget<Table>(find.byType(Table));
      expect(tallTable.children.length, 33);
      for (final row in tallTable.children) {
        expect(row.children.length, 2);
      }
      expect(find.text('⋮'), findsOneWidget);
      expect(find.text('⋯'), findsNothing);

      final wideMatrix = _buildCompactMatrix(2, 30);
      await tester.pumpWidget(
        _wrapLatex(GrassBagLatexMath(latex: wideMatrix, isDisplay: true)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final wideTable = tester.widget<Table>(find.byType(Table));
      expect(wideTable.children.length, 2);
      for (final row in wideTable.children) {
        expect(row.children.length, 25);
      }
      expect(find.text('⋯'), findsNWidgets(2));
      expect(find.text('⋮'), findsNothing);
    });

    testWidgets('16 KB oversized formula degrades to plain text without bloating the AST LRU cache',
        (tester) async {
      clearLatexAstCacheForTest();
      expect(latexAstCacheSizeForTest, 0);

      // Prime cache with 1 valid formula.
      expect(GrassBagLatexMath.prefersBaselineAlignment('E = mc^2'), isTrue);
      expect(latexAstCacheSizeForTest, 1);

      final hugeFormula = List<String>.filled(2048, r'\frac{a}{b}+').join();
      expect(hugeFormula.length, greaterThan(16384));

      // Plain-text fallback is single-line (no tall 2D AST nodes) and must NOT be cached.
      expect(GrassBagLatexMath.prefersBaselineAlignment(hugeFormula), isTrue);
      expect(latexAstCacheSizeForTest, 1);

      await tester.pumpWidget(
        _wrapLatex(
          GrassBagLatexMath(
            latex: hugeFormula,
            isDisplay: true,
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(latexAstCacheSizeForTest, 1);
      expect(find.textContaining('…'), findsOneWidget);
    });

    testWidgets('regular valid LaTeX formulas (fractions, radicals, scripts, matrices, CJK) render unchanged',
        (tester) async {
      expect(GrassBagLatexMath.prefersBaselineAlignment('x_1 + y^2 = z'), isTrue);
      expect(GrassBagLatexMath.prefersBaselineAlignment(r'\frac{a}{b}'), isFalse);
      expect(GrassBagLatexMath.prefersBaselineAlignment(r'\sqrt[3]{x}'), isFalse);

      await tester.pumpWidget(
        _wrapLatex(
          const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              GrassBagLatexMath(
                latex: r'E = \frac{m c^2}{\sqrt{1 - \frac{v^2}{c^2}}}',
                isDisplay: true,
              ),
              GrassBagLatexMath(
                latex: r'\mathbf{\alpha + \beta} = \sqrt[3]{27} + x_i^2',
                isDisplay: false,
              ),
              GrassBagLatexMath(
                latex: r'\begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}',
                isDisplay: true,
              ),
              GrassBagLatexMath(
                latex: r'\text{动能} = \frac{1}{2} m v^2',
                isDisplay: true,
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagLatexMath), findsNWidgets(4));
      expect(find.text('动能'), findsOneWidget);
      expect(find.text('α'), findsOneWidget);
      expect(find.text('β'), findsOneWidget);
      expect(find.text('27'), findsOneWidget);

      final smallTable = tester.widget<Table>(find.byType(Table));
      expect(smallTable.children.length, 2);
      expect(smallTable.children[0].children.length, 2);
      expect(smallTable.children[1].children.length, 2);
      expect(find.text('⋯'), findsNothing);
      expect(find.text('⋮'), findsNothing);
    });
  });

  group('GbDeclarativeSurface Picker & Segmented handler bounds safety', () {
    GbElementNode findPicker(GbSurfaceTree tree) {
      return tree.nodes.values.firstWhere((n) => n.kind == GbElement.picker);
    }

    test('picker handler tolerates double, negative, out-of-bounds, non-finite, null and String values', () {
      final changes = <(String, Object?)>[];
      final actions = <GbUiAction>[];

      final surface = GbDeclarativeSurface.miniApp(
        onChange: (k, v) => changes.add((k, v)),
        onAction: (_, a) => actions.add(a),
        copy: (_) {},
      );

      final tree = surface.compile(
        {
          'type': 'picker',
          'bind': 'env',
          'label': '环境',
          'options': [
            {'label': '开发', 'value': 'dev'},
            {'label': '预发', 'value': 'staging'},
            {'label': '生产', 'value': 'prod'},
          ],
        },
        expression: const GbExpressionContext(state: {'env': 'dev'}),
      );
      expect(tree, isNotNull);

      final picker = findPicker(tree!);
      final handler = picker.handlers[GbInput.change]!;

      // Invalid / out-of-bounds payloads from native channels must never throw or fire onChange.
      for (final bad in <Object?>[
        -1,
        -100,
        -0.9,
        3,
        42,
        3.0,
        999.9,
        double.nan,
        double.infinity,
        double.negativeInfinity,
        null,
        '1',
        'prod',
        true,
        <String, Object>{},
        <Object>[],
      ]) {
        expect(
          () => handler(bad),
          returnsNormally,
          reason: 'picker handler should ignore invalid payload: $bad',
        );
      }
      expect(changes, isEmpty);
      expect(actions, isEmpty);

      // Valid double index from JSON/native bridge (e.g. 1.0) resolves safely to 'staging'.
      expect(() => handler(1.0), returnsNormally);
      expect(changes, [('env', 'staging')]);

      // Valid int index resolves safely to 'prod'.
      expect(() => handler(2), returnsNormally);
      expect(changes, [('env', 'staging'), ('env', 'prod')]);
      expect(actions, isEmpty);
    });

    test('segmented control in value mode fires onChange action with int index on double input', () {
      final changes = <(String, Object?)>[];
      final actions = <GbUiAction>[];

      final surface = GbDeclarativeSurface.miniApp(
        onChange: (k, v) => changes.add((k, v)),
        onAction: (_, a) => actions.add(a),
        copy: (_) {},
      );

      final tree = surface.compile(
        {
          'type': 'segmented',
          'bind': 'env',
          'options': [
            {'label': '开发', 'value': 'dev'},
            {'label': '预发', 'value': 'staging'},
            {'label': '生产', 'value': 'prod'},
          ],
          'onChange': {'type': 'set', 'target': 'env'},
        },
        expression: const GbExpressionContext(state: {'env': 'dev'}),
      );
      expect(tree, isNotNull);

      final picker = findPicker(tree!);
      final handler = picker.handlers[GbInput.change]!;

      for (final bad in <Object?>[-1, 3, double.nan, null, '1']) {
        expect(() => handler(bad), returnsNormally);
      }
      expect(changes, isEmpty);
      expect(actions, isEmpty);

      handler(1.0);
      expect(changes, [('env', 'staging')]);
      expect(actions, hasLength(1));
      expect(actions.single.payload?['index'], 1);
      expect(actions.single.value, 'staging');
    });

    test('segmented control in index valueMode safely handles double and rejects out-of-bounds/invalid types', () {
      final changes = <(String, Object?)>[];
      final actions = <GbUiAction>[];

      final surface = GbDeclarativeSurface.miniApp(
        onChange: (k, v) => changes.add((k, v)),
        onAction: (_, a) => actions.add(a),
        copy: (_) {},
      );

      final tree = surface.compile(
        {
          'type': 'segmented',
          'bind': 'tab',
          'valueMode': 'index',
          'labels': ['全部', '进行中'],
          'onChange': {'type': 'set', 'target': 'tab'},
        },
        expression: const GbExpressionContext(state: {'tab': 0}),
      );
      expect(tree, isNotNull);

      final picker = findPicker(tree!);
      final handler = picker.handlers[GbInput.change]!;

      for (final bad in <Object?>[-1, 2, 10, double.nan, double.infinity, null, '0']) {
        expect(() => handler(bad), returnsNormally);
      }
      expect(changes, isEmpty);
      expect(actions, isEmpty);

      // In index mode, double 1.0 is normalized to int 1 (both value and payload['index']).
      handler(1.0);
      expect(changes, [('tab', 1)]);
      expect(changes.single.$2, isA<int>());
      expect(actions.single.payload?['index'], 1);
    });

    test('stepper handler ignores non-finite double values without throwing UnsupportedError', () {
      final changes = <(String, Object?)>[];

      final surface = GbDeclarativeSurface.miniApp(
        onChange: (k, v) => changes.add((k, v)),
        onAction: (_, __) {},
        copy: (_) {},
      );

      final tree = surface.compile(
        {
          'type': 'stepper',
          'bind': 'count',
          'label': '数量',
          'min': 0,
          'max': 10,
          'step': 1,
        },
        expression: const GbExpressionContext(state: {'count': 2}),
      );
      expect(tree, isNotNull);

      final stepper = tree!.nodes.values.firstWhere((n) => n.kind == GbElement.stepper);
      final handler = stepper.handlers[GbInput.change]!;

      expect(() => handler(double.nan), returnsNormally);
      expect(() => handler(double.infinity), returnsNormally);
      expect(() => handler(double.negativeInfinity), returnsNormally);
      expect(changes, isEmpty);

      handler(3.0);
      expect(changes, [('count', 3)]);
    });
  });
}
