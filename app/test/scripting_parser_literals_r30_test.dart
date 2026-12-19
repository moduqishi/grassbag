import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/scripting_parser.dart';

ScExpr _parseSingleExpr(String exprSource) {
  final program = ScriptingParser.parse('($exprSource);');
  final stmt = program.body.single as ScExprStmt;
  return stmt.expr;
}

String _parseStringValue(String literalSource) {
  final expr = _parseSingleExpr(literalSource) as ScLiteralExpr;
  return expr.value as String;
}

ScRegexLiteralExpr _parseRegexExpr(String literalSource) {
  return _parseSingleExpr(literalSource) as ScRegexLiteralExpr;
}

Matcher _throwsSyntaxErrorAt({required int line, required int column}) {
  return throwsA(
    isA<ScriptingSyntaxError>()
        .having((e) => e.line, 'line', line)
        .having((e) => e.column, 'column', column),
  );
}

void main() {
  group('R30-A3: _readEscape() escapes and Unicode validation', () {
    test('supports \\b, \\f, \\v in strings and template literals', () {
      expect(_parseStringValue(r'"\b\f\v"'), '\b\f\v');
      expect(_parseStringValue(r"'\b\f\v'"), '\b\f\v');
      expect(_parseStringValue(r'"\b\f\v"').codeUnits, [0x08, 0x0C, 0x0B]);

      final tpl = _parseSingleExpr(r'`a\b\f\vb`') as ScTemplateLiteralExpr;
      expect(tpl.parts.single.text, 'a\b\f\vb');
    });

    test('parses valid \\u{...} and \\uXXXX Unicode escapes', () {
      expect(_parseStringValue(r'"\u{0}"'), '\x00');
      expect(_parseStringValue(r'"\u{41}"'), 'A');
      expect(_parseStringValue(r'"\u{000000000041}"'), 'A');
      expect(_parseStringValue(r'"\u{1F600}"'), '😀');
      expect(_parseStringValue(r'"\u{10FFFF}"'), String.fromCharCode(0x10FFFF));
      expect(_parseStringValue(r'"\u0041\u4E2D\u0000\uFFFF"'), 'A中\x00\uFFFF');
      expect(_parseStringValue(r'"\uD83D\uDE00"'), '😀');

      final tpl = _parseSingleExpr(r'`hi \u{1F600} \u0041`') as ScTemplateLiteralExpr;
      expect(tpl.parts.single.text, 'hi 😀 A');
    });

    test('rejects out-of-range \\u{...} code points with ScriptingSyntaxError instead of RangeError', () {
      // 'const s = "\u{110000}";' -> '\' is at line 1, col 12
      expect(
        () => ScriptingParser.parse(r'const s = "\u{110000}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u{99999999999999999999}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse('const a = 1;\nconst s = `ok \\u{110000}`;'),
        _throwsSyntaxErrorAt(line: 2, column: 15),
      );
    });

    test('rejects empty, unclosed, and non-hex \\u{...} escapes with accurate line/col', () {
      expect(
        () => ScriptingParser.parse(r'const s = "\u{}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u{1F600'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse('const s = "\\u{1F600\n}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u{zzzz}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u{+41}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u{-1}";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
    });

    test('rejects truncated and non-hex \\uXXXX escapes with accurate line/col', () {
      expect(
        () => ScriptingParser.parse(r'const s = "\u123g";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u+041";'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u12"'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse(r'const s = "\u12'),
        _throwsSyntaxErrorAt(line: 1, column: 12),
      );
      expect(
        () => ScriptingParser.parse('const a = 1;\nconst s = "ab\\u";'),
        _throwsSyntaxErrorAt(line: 2, column: 14),
      );
    });
  });

  group('R30-A3: _parseRegexLiteral() validation', () {
    test('parses valid regex literals including character classes and all valid flags', () {
      final r1 = _parseRegexExpr(r'/abc/');
      expect(r1.pattern, 'abc');
      expect(r1.flags, '');

      final r2 = _parseRegexExpr(r'/[a/b]\/foo\d+/dgimsuvy');
      expect(r2.pattern, r'[a/b]\/foo\d+');
      expect(r2.flags, 'dgimsuvy');
    });

    test('rejects unclosed regex literals at EOF with accurate line/col', () {
      // 'const r = /abc' -> '/' at line 1, col 11
      expect(
        () => ScriptingParser.parse('const r = /abc'),
        _throwsSyntaxErrorAt(line: 1, column: 11),
      );
      expect(
        () => ScriptingParser.parse(r'const r = /abc\'),
        _throwsSyntaxErrorAt(line: 1, column: 11),
      );
      expect(
        () => ScriptingParser.parse('const r = /[abc/'),
        _throwsSyntaxErrorAt(line: 1, column: 11),
      );
      expect(
        () => ScriptingParser.parse('const x = 1;\nconst r = /unclosed'),
        _throwsSyntaxErrorAt(line: 2, column: 11),
      );
    });

    test('rejects unescaped and escaped line terminators inside regex literals', () {
      // 'const r = /abc\ndef/' -> '\n' at line 1, col 15
      expect(
        () => ScriptingParser.parse('const r = /abc\ndef/'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse('const r = /abc\rdef/'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse('const r = /abc\u2028def/'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse('const r = /abc\u2029def/'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      // Escaped line terminator: 'const r = /abc\\\ndef/' -> '\n' at line 1, col 16
      expect(
        () => ScriptingParser.parse('const r = /abc\\\ndef/'),
        _throwsSyntaxErrorAt(line: 1, column: 16),
      );
    });

    test('rejects invalid and duplicate regex flags with accurate line/col', () {
      // 'const r = /abc/z;' -> 'z' at line 1, col 16
      expect(
        () => ScriptingParser.parse('const r = /abc/z;'),
        _throwsSyntaxErrorAt(line: 1, column: 16),
      );
      // 'const r = /abc/g1;' -> '1' at line 1, col 17
      expect(
        () => ScriptingParser.parse('const r = /abc/g1;'),
        _throwsSyntaxErrorAt(line: 1, column: 17),
      );
      // 'const r = /abc/gg;' -> second 'g' at line 1, col 17
      expect(
        () => ScriptingParser.parse('const r = /abc/gg;'),
        _throwsSyntaxErrorAt(line: 1, column: 17),
      );
      // 'const r = /abc/gig;' -> second 'g' at line 1, col 18
      expect(
        () => ScriptingParser.parse('const r = /abc/gig;'),
        _throwsSyntaxErrorAt(line: 1, column: 18),
      );
      // Multi-line check: line 3, col 17
      expect(
        () => ScriptingParser.parse('const a = 1;\nconst b = 2;\nconst r = /abc/iq;'),
        _throwsSyntaxErrorAt(line: 3, column: 17),
      );
    });
  });

  group('R30-A3: _parseStringLiteral() unescaped newline rejection', () {
    test('allows line continuations and multiline template literals', () {
      expect(_parseStringValue('"hello\\\nworld"'), 'helloworld');
      expect(_parseStringValue("'hello\\\r\nworld'"), 'helloworld');
      expect(_parseStringValue('"hello\\\rworld"'), 'helloworld');
      expect(_parseStringValue(r'"hello\nworld\r!"'), 'hello\nworld\r!');

      final tpl = _parseSingleExpr('`line1\nline2\r\nline3`') as ScTemplateLiteralExpr;
      expect(tpl.parts.single.text, 'line1\nline2\r\nline3');
    });

    test('rejects unescaped \\n and \\r in single and double quoted strings with accurate line/col', () {
      // 'const s = "abc\ndef";' -> '\n' at line 1, col 15
      expect(
        () => ScriptingParser.parse('const s = "abc\ndef";'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse('const s = "abc\rdef";'),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse("const s = 'abc\ndef';"),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      expect(
        () => ScriptingParser.parse("const s = 'abc\r\ndef';"),
        _throwsSyntaxErrorAt(line: 1, column: 15),
      );
      // Multi-line source: unescaped newline on line 2, col 15
      expect(
        () => ScriptingParser.parse('const a = 1;\nconst s = "xyz\n123";'),
        _throwsSyntaxErrorAt(line: 2, column: 15),
      );
    });
  });
}
