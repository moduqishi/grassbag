/// Pure-Dart TypeScript / TSX / JSX / ES2022 Lexer & Recursive-Descent Parser
/// powering GrassBag's iOS Scripting-compatible Mini-App Runtime.
///
/// Zero native FFI or WebView eval dependencies — runs deterministically across
/// Android, iOS, iPadOS, macOS, Web, and `flutter test`!
library;

class ScriptingSyntaxError implements Exception {
  const ScriptingSyntaxError(this.message, {this.line = 1, this.column = 1});

  final String message;
  final int line;
  final int column;

  @override
  String toString() => 'Scripting 语法错误 (第 $line 行, 第 $column 列): $message';
}

// ---------------------------------------------------------------------------
// AST Nodes
// ---------------------------------------------------------------------------

sealed class ScNode {
  const ScNode();
}

sealed class ScStmt extends ScNode {
  const ScStmt();
}

sealed class ScExpr extends ScNode {
  const ScExpr();
}

class ScProgram extends ScNode {
  const ScProgram(this.body);
  final List<ScStmt> body;
}

class ScBlockStmt extends ScStmt {
  const ScBlockStmt(this.body);
  final List<ScStmt> body;
}

class ScEmptyStmt extends ScStmt {
  const ScEmptyStmt();
}

class ScExprStmt extends ScStmt {
  const ScExprStmt(this.expr);
  final ScExpr expr;
}

class ScImportSpecifier {
  const ScImportSpecifier({required this.imported, required this.local});
  final String imported;
  final String local;
}

class ScImportDecl extends ScStmt {
  const ScImportDecl({
    required this.source,
    this.defaultName,
    this.namespaceName,
    this.named = const [],
  });
  final String source;
  final String? defaultName;
  final String? namespaceName;
  final List<ScImportSpecifier> named;
}

class ScExportDefaultDecl extends ScStmt {
  const ScExportDefaultDecl(this.declaration);
  final ScNode declaration; // ScFuncDecl or ScExpr
}

class ScExportNamedDecl extends ScStmt {
  const ScExportNamedDecl({this.declaration, this.specifiers = const []});
  final ScStmt? declaration;
  final List<ScImportSpecifier> specifiers;
}

sealed class ScPattern {
  const ScPattern();
}

class ScIdentPattern extends ScPattern {
  const ScIdentPattern(this.name, {this.defaultValue});
  final String name;
  final ScExpr? defaultValue;
}

class ScArrayPattern extends ScPattern {
  const ScArrayPattern(this.elements, {this.restName, this.defaultValue});
  final List<ScPattern?> elements;
  final String? restName;
  final ScExpr? defaultValue;
}

class ScObjectPatternProp {
  const ScObjectPatternProp({required this.key, required this.pattern});
  final String key;
  final ScPattern pattern;
}

class ScObjectPattern extends ScPattern {
  const ScObjectPattern(this.properties, {this.restName, this.defaultValue});
  final List<ScObjectPatternProp> properties;
  final String? restName;
  final ScExpr? defaultValue;
}

class ScVarDeclarator {
  const ScVarDeclarator({required this.pattern, this.init});
  final ScPattern pattern;
  final ScExpr? init;
}

class ScVarDecl extends ScStmt {
  const ScVarDecl({required this.kind, required this.declarations});
  final String kind; // const | let | var
  final List<ScVarDeclarator> declarations;
}

class ScFuncParam {
  const ScFuncParam({required this.pattern, this.isRest = false});
  final ScPattern pattern;
  final bool isRest;
}

class ScFuncDecl extends ScStmt {
  const ScFuncDecl({
    required this.name,
    required this.params,
    required this.body,
    this.isAsync = false,
  });
  final String name;
  final List<ScFuncParam> params;
  final ScBlockStmt body;
  final bool isAsync;
}

class ScEnumMember {
  const ScEnumMember({required this.name, this.value});
  final String name;
  final ScExpr? value;
}

class ScEnumDecl extends ScStmt {
  const ScEnumDecl({required this.name, required this.members});
  final String name;
  final List<ScEnumMember> members;
}

class ScReturnStmt extends ScStmt {
  const ScReturnStmt(this.argument);
  final ScExpr? argument;
}

class ScIfStmt extends ScStmt {
  const ScIfStmt({required this.test, required this.consequent, this.alternate});
  final ScExpr test;
  final ScStmt consequent;
  final ScStmt? alternate;
}

class ScWhileStmt extends ScStmt {
  const ScWhileStmt({required this.test, required this.body});
  final ScExpr test;
  final ScStmt body;
}

class ScDoWhileStmt extends ScStmt {
  const ScDoWhileStmt({required this.body, required this.test});
  final ScStmt body;
  final ScExpr test;
}

class ScForStmt extends ScStmt {
  const ScForStmt({this.init, this.test, this.update, required this.body});
  final ScNode? init; // ScVarDecl or ScExpr
  final ScExpr? test;
  final ScExpr? update;
  final ScStmt body;
}

class ScForOfInStmt extends ScStmt {
  const ScForOfInStmt({
    required this.isIn,
    required this.declKind,
    required this.left,
    required this.right,
    required this.body,
  });
  final bool isIn; // true = for..in, false = for..of
  final String? declKind;
  final ScPattern left;
  final ScExpr right;
  final ScStmt body;
}

class ScSwitchCase {
  const ScSwitchCase({this.test, required this.consequent});
  final ScExpr? test; // null = default
  final List<ScStmt> consequent;
}

class ScSwitchStmt extends ScStmt {
  const ScSwitchStmt({required this.discriminant, required this.cases});
  final ScExpr discriminant;
  final List<ScSwitchCase> cases;
}

class ScBreakStmt extends ScStmt {
  const ScBreakStmt();
}

class ScContinueStmt extends ScStmt {
  const ScContinueStmt();
}

class ScThrowStmt extends ScStmt {
  const ScThrowStmt(this.argument);
  final ScExpr argument;
}

class ScTryStmt extends ScStmt {
  const ScTryStmt({
    required this.block,
    this.catchParam,
    this.catchBlock,
    this.finallyBlock,
  });
  final ScBlockStmt block;
  final String? catchParam;
  final ScBlockStmt? catchBlock;
  final ScBlockStmt? finallyBlock;
}

// Expressions ---------------------------------------------------------------

class ScLiteralExpr extends ScExpr {
  const ScLiteralExpr(this.value);
  final Object? value;
}

class ScRegexLiteralExpr extends ScExpr {
  const ScRegexLiteralExpr(this.pattern, this.flags);
  final String pattern;
  final String flags;
}

class ScIdentExpr extends ScExpr {
  const ScIdentExpr(this.name);
  final String name;
}

class ScTemplatePart {
  const ScTemplatePart({this.text, this.expr});
  final String? text;
  final ScExpr? expr;
}

class ScTemplateLiteralExpr extends ScExpr {
  const ScTemplateLiteralExpr(this.parts);
  final List<ScTemplatePart> parts;
}

class ScArrayEntry {
  const ScArrayEntry(this.expr, {this.isSpread = false});
  final ScExpr expr;
  final bool isSpread;
}

class ScArrayExpr extends ScExpr {
  const ScArrayExpr(this.elements);
  final List<ScArrayEntry> elements;
}

class ScObjectEntry {
  const ScObjectEntry({this.keyExpr, this.staticKey, required this.value, this.isSpread = false});
  final ScExpr? keyExpr;
  final String? staticKey;
  final ScExpr value;
  final bool isSpread;
}

class ScObjectExpr extends ScExpr {
  const ScObjectExpr(this.entries);
  final List<ScObjectEntry> entries;
}

class ScFuncExpr extends ScExpr {
  const ScFuncExpr({
    this.name,
    required this.params,
    required this.body,
    this.isAsync = false,
  });
  final String? name;
  final List<ScFuncParam> params;
  final ScNode body; // ScBlockStmt or ScExpr
  final bool isAsync;
}

class ScUnaryExpr extends ScExpr {
  const ScUnaryExpr(this.op, this.argument);
  final String op;
  final ScExpr argument;
}

class ScUpdateExpr extends ScExpr {
  const ScUpdateExpr(this.op, this.argument, {required this.prefix});
  final String op; // ++ | --
  final ScExpr argument;
  final bool prefix;
}

class ScBinaryExpr extends ScExpr {
  const ScBinaryExpr(this.op, this.left, this.right);
  final String op;
  final ScExpr left;
  final ScExpr right;
}

class ScConditionalExpr extends ScExpr {
  const ScConditionalExpr(this.test, this.consequent, this.alternate);
  final ScExpr test;
  final ScExpr consequent;
  final ScExpr alternate;
}

class ScAssignExpr extends ScExpr {
  const ScAssignExpr(this.op, this.left, this.right);
  final String op; // = | += | -= | *= | /= | %= | ??= | ||= | &&=
  final ScExpr left;
  final ScExpr right;
}

class ScMemberExpr extends ScExpr {
  const ScMemberExpr({
    required this.object,
    required this.property,
    this.computed = false,
    this.optional = false,
  });
  final ScExpr object;
  final ScExpr property; // ScLiteralExpr(String) when !computed
  final bool computed;
  final bool optional;
}

class ScCallArg {
  const ScCallArg(this.expr, {this.isSpread = false});
  final ScExpr expr;
  final bool isSpread;
}

class ScCallExpr extends ScExpr {
  const ScCallExpr({
    required this.callee,
    required this.args,
    this.optional = false,
  });
  final ScExpr callee;
  final List<ScCallArg> args;
  final bool optional;
}

class ScNewExpr extends ScExpr {
  const ScNewExpr({required this.callee, required this.args});
  final ScExpr callee;
  final List<ScCallArg> args;
}

class ScAwaitExpr extends ScExpr {
  const ScAwaitExpr(this.argument);
  final ScExpr argument;
}

class ScJsxAttr {
  const ScJsxAttr({this.name, this.value, this.spreadExpr});
  final String? name;
  final ScExpr? value; // null -> boolean true
  final ScExpr? spreadExpr;
}

class ScJsxElementExpr extends ScExpr {
  const ScJsxElementExpr({
    required this.tagName,
    required this.attributes,
    required this.children,
    this.isFragment = false,
  });
  final String tagName; // e.g. 'VStack', 'Chart.BarMark', or '' for fragment
  final List<ScJsxAttr> attributes;
  final List<ScExpr> children;
  final bool isFragment;
}

// ---------------------------------------------------------------------------
// Character-Level TSX / TypeScript Recursive-Descent Parser
// ---------------------------------------------------------------------------

class ScriptingParser {
  ScriptingParser(this._src) : _len = _src.length;

  final String _src;
  final int _len;
  int _pos = 0;

  static ScProgram parse(String source) {
    final p = ScriptingParser(source);
    return p._parseProgram();
  }

  ({int line, int col}) _lineCol([int? at]) {
    final target = (at ?? _pos).clamp(0, _len);
    var line = 1;
    var col = 1;
    for (var i = 0; i < target; i++) {
      if (_src.codeUnitAt(i) == 0x0A) {
        line++;
        col = 1;
      } else {
        col++;
      }
    }
    return (line: line, col: col);
  }

  Never _fail(String msg, [int? at]) {
    final lc = _lineCol(at);
    throw ScriptingSyntaxError(msg, line: lc.line, column: lc.col);
  }

  bool get _eof => _pos >= _len;

  int _peek([int offset = 0]) => (_pos + offset < _len) ? _src.codeUnitAt(_pos + offset) : -1;

  bool _startsWith(String s) {
    if (_pos + s.length > _len) return false;
    return _src.startsWith(s, _pos);
  }

  bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F || // _
      c == 0x24 || // $
      c >= 0x80;

  bool _isIdentPart(int c) => _isIdentStart(c) || (c >= 0x30 && c <= 0x39);

  bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A || c == 0xFEFF;

  void _skipWs() {
    while (_pos < _len) {
      final c = _src.codeUnitAt(_pos);
      if (_isSpace(c)) {
        _pos++;
        continue;
      }
      if (c == 0x2F /* / */ && _pos + 1 < _len) {
        final next = _src.codeUnitAt(_pos + 1);
        if (next == 0x2F) {
          _pos += 2;
          while (_pos < _len && _src.codeUnitAt(_pos) != 0x0A) {
            _pos++;
          }
          continue;
        }
        if (next == 0x2A) {
          _pos += 2;
          while (_pos + 1 < _len &&
              !(_src.codeUnitAt(_pos) == 0x2A && _src.codeUnitAt(_pos + 1) == 0x2F)) {
            _pos++;
          }
          _pos = (_pos + 2).clamp(0, _len);
          continue;
        }
      }
      break;
    }
  }

  bool _hasLineBreakBeforeNextToken() {
    var i = _pos;
    while (i < _len) {
      final c = _src.codeUnitAt(i);
      if (c == 0x0A || c == 0x0D) return true;
      if (c == 0x20 || c == 0x09) {
        i++;
        continue;
      }
      if (c == 0x2F && i + 1 < _len && _src.codeUnitAt(i + 1) == 0x2F) {
        return true;
      }
      break;
    }
    return false;
  }

  bool _matchKeyword(String kw) {
    _skipWs();
    if (!_startsWith(kw)) return false;
    final after = _pos + kw.length;
    if (after < _len && _isIdentPart(_src.codeUnitAt(after))) return false;
    _pos = after;
    return true;
  }

  bool _peekKeyword(String kw) {
    final saved = _pos;
    final ok = _matchKeyword(kw);
    _pos = saved;
    return ok;
  }

  bool _matchSym(String sym) {
    _skipWs();
    if (!_startsWith(sym)) return false;
    _pos += sym.length;
    return true;
  }

  void _expectSym(String sym) {
    if (!_matchSym(sym)) {
      _fail('缺少符号 "$sym"');
    }
  }

  void _consumeOptionalSemicolon() {
    _skipWs();
    if (_peek() == 0x3B) _pos++;
  }

  String _parseIdent() {
    _skipWs();
    final start = _pos;
    if (_eof || !_isIdentStart(_peek())) {
      _fail('缺少标识符');
    }
    _pos++;
    while (!_eof && _isIdentPart(_peek())) {
      _pos++;
    }
    return _src.substring(start, _pos);
  }

  String _parsePropertyName() {
    _skipWs();
    final c = _peek();
    if (c == 0x27 || c == 0x22) return _parseStringLiteral();
    if (_isDigit(c)) return _parseNumberLiteral().toString();
    return _parseIdent();
  }

  // -------------------------------------------------------------------------
  // TypeScript Type Skipping Helpers
  // -------------------------------------------------------------------------

  void _skipTypeAnnotation() {
    _skipWs();
    if (!_matchSym(':')) return;
    _skipTypeExpr();
  }

  void _skipTypeExpr({bool stopAtComma = true, bool stopAtAssign = true}) {
    _skipWs();
    var angle = 0;
    var paren = 0;
    var brace = 0;
    var bracket = 0;
    var expectTypeAtom = true;
    while (!_eof) {
      _skipWs();
      if (_eof) break;
      final c = _peek();

      // Terminate type expression at depth 0
      if (angle == 0 && paren == 0 && brace == 0 && bracket == 0) {
        if (c == 0x3B /* ; */ || c == 0x29 /* ) */ || c == 0x5D /* ] */) break;
        if (stopAtComma && c == 0x2C /* , */) break;
        if (stopAtAssign && c == 0x3D /* = */ && _peek(1) != 0x3E /* => */) break;
        if (!expectTypeAtom && c == 0x7B /* { */) break; // function body `{`
        if (!expectTypeAtom && _startsWith('=>')) break;
        if (!expectTypeAtom && _isIdentStart(c)) {
          final saved = _pos;
          final w = _parseIdent();
          if (w == 'is' || w == 'extends' || w == 'keyof' || w == 'typeof' || w == 'readonly') {
            expectTypeAtom = true;
            continue;
          }
          _pos = saved;
          break;
        }
      }

      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        expectTypeAtom = false;
        continue;
      }
      if (c == 0x3C /* < */) {
        angle++;
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x3E /* > */) {
        if (angle > 0) {
          angle--;
          _pos++;
          expectTypeAtom = false;
          continue;
        }
        break;
      }
      if (c == 0x28 /* ( */) {
        paren++;
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x29 /* ) */) {
        if (paren > 0) {
          paren--;
          _pos++;
          expectTypeAtom = false;
          continue;
        }
        break;
      }
      if (c == 0x7B /* { */) {
        brace++;
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x7D /* } */) {
        if (brace > 0) {
          brace--;
          _pos++;
          expectTypeAtom = false;
          continue;
        }
        break;
      }
      if (c == 0x5B /* [ */) {
        bracket++;
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x5D /* ] */) {
        if (bracket > 0) {
          bracket--;
          _pos++;
          expectTypeAtom = false;
          continue;
        }
        break;
      }
      if (_startsWith('=>')) {
        _pos += 2;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x7C /* | */ || c == 0x26 /* & */ || c == 0x2E /* . */) {
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (c == 0x3F /* ? */ || c == 0x3A /* : */ || c == 0x2C /* , */) {
        _pos++;
        expectTypeAtom = true;
        continue;
      }
      if (_isIdentStart(c) || _isDigit(c)) {
        _pos++;
        while (!_eof && _isIdentPart(_peek())) {
          _pos++;
        }
        expectTypeAtom = false;
        continue;
      }
      _pos++;
    }
  }

  void _skipOptionalGenericParams() {
    _skipWs();
    if (_peek() != 0x3C /* < */) return;
    final saved = _pos;
    _pos++;
    var depth = 1;
    while (!_eof && depth > 0) {
      final c = _peek();
      if (c == 0x3C) {
        depth++;
      } else if (c == 0x3E) {
        depth--;
      } else if (c == 0x3B || c == 0x7B) {
        _pos = saved;
        return;
      }
      _pos++;
    }
    if (depth != 0) _pos = saved;
  }

  /// Speculatively skips TS generic call arguments (`useState<Todo[]>([])`) ONLY when followed by `(`.
  bool _trySkipGenericCallTypeArgs() {
    _skipWs();
    if (_peek() != 0x3C) return false;
    final saved = _pos;
    _pos++;
    var angle = 1;
    var paren = 0;
    var brace = 0;
    var bracket = 0;
    while (!_eof && angle > 0) {
      final c = _peek();
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      if (c == 0x3B || c == 0x0A) {
        if (brace == 0 && paren == 0 && bracket == 0) {
          _pos = saved;
          return false;
        }
      }
      if (c == 0x3C) {
        angle++;
      } else if (c == 0x3E) {
        // Skip `=>` inside function type argument e.g. `useCallback<(x: number) => void>(...)`
        if (_pos > 0 && _src.codeUnitAt(_pos - 1) == 0x3D) {
          _pos++;
          continue;
        }
        angle--;
      } else if (c == 0x28) {
        paren++;
      } else if (c == 0x29) {
        paren--;
        if (paren < 0) {
          _pos = saved;
          return false;
        }
      } else if (c == 0x7B) {
        brace++;
      } else if (c == 0x7D) {
        brace--;
        if (brace < 0) {
          _pos = saved;
          return false;
        }
      } else if (c == 0x5B) {
        bracket++;
      } else if (c == 0x5D) {
        bracket--;
        if (bracket < 0) {
          _pos = saved;
          return false;
        }
      }
      _pos++;
    }
    if (angle != 0) {
      _pos = saved;
      return false;
    }
    _skipWs();
    if (_peek() == 0x28 /* ( */) {
      return true;
    }
    _pos = saved;
    return false;
  }

  void _skipBalancedBraces() {
    _expectSym('{');
    var depth = 1;
    while (!_eof && depth > 0) {
      _skipWs();
      if (_eof) break;
      final c = _peek();
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      if (c == 0x7B) depth++;
      if (c == 0x7D) depth--;
      _pos++;
    }
  }

  // -------------------------------------------------------------------------
  // Statements
  // -------------------------------------------------------------------------

  ScProgram _parseProgram() {
    final stmts = <ScStmt>[];
    while (true) {
      _skipWs();
      if (_eof) break;
      final stmt = _parseStmt();
      if (stmt is! ScEmptyStmt) stmts.add(stmt);
    }
    return ScProgram(stmts);
  }

  ScStmt _parseStmt() {
    _skipWs();
    if (_eof) return const ScEmptyStmt();
    if (_peek() == 0x3B) {
      _pos++;
      return const ScEmptyStmt();
    }
    if (_peek() == 0x7B) return _parseBlockStmt();
    if (_peekKeyword('import')) return _parseImportDecl();
    if (_peekKeyword('export')) return _parseExportDecl();
    if (_peekKeyword('interface')) {
      _matchKeyword('interface');
      _parseIdent();
      _skipOptionalGenericParams();
      if (_matchKeyword('extends')) {
        while (!_eof && _peek() != 0x7B) {
          _pos++;
        }
      }
      _skipBalancedBraces();
      return const ScEmptyStmt();
    }
    if (_peekKeyword('type')) {
      final saved = _pos;
      _matchKeyword('type');
      _skipWs();
      if (!_eof && _isIdentStart(_peek())) {
        _parseIdent();
        _skipOptionalGenericParams();
        if (_matchSym('=')) {
          _skipTypeExpr(stopAtComma: false, stopAtAssign: false);
          _consumeOptionalSemicolon();
          return const ScEmptyStmt();
        }
      }
      _pos = saved;
    }
    if (_peekKeyword('enum')) return _parseEnumDecl();
    if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
      return _parseVarDecl();
    }
    if (_peekKeyword('async')) {
      final saved = _pos;
      _matchKeyword('async');
      if (_peekKeyword('function')) {
        return _parseFuncDecl(isAsync: true);
      }
      _pos = saved;
    }
    if (_peekKeyword('function')) return _parseFuncDecl(isAsync: false);
    if (_peekKeyword('if')) return _parseIfStmt();
    if (_peekKeyword('while')) return _parseWhileStmt();
    if (_peekKeyword('do')) return _parseDoWhileStmt();
    if (_peekKeyword('for')) return _parseForStmt();
    if (_peekKeyword('switch')) return _parseSwitchStmt();
    if (_peekKeyword('return')) return _parseReturnStmt();
    if (_peekKeyword('break')) {
      _matchKeyword('break');
      _consumeOptionalSemicolon();
      return const ScBreakStmt();
    }
    if (_peekKeyword('continue')) {
      _matchKeyword('continue');
      _consumeOptionalSemicolon();
      return const ScContinueStmt();
    }
    if (_peekKeyword('throw')) {
      _matchKeyword('throw');
      final arg = _parseExpr();
      _consumeOptionalSemicolon();
      return ScThrowStmt(arg);
    }
    if (_peekKeyword('try')) return _parseTryStmt();

    final expr = _parseExpr();
    _consumeOptionalSemicolon();
    return ScExprStmt(expr);
  }

  ScBlockStmt _parseBlockStmt() {
    _expectSym('{');
    final body = <ScStmt>[];
    while (true) {
      _skipWs();
      if (_eof) _fail('代码块缺少闭合大括号 "}"');
      if (_peek() == 0x7D) {
        _pos++;
        break;
      }
      final stmt = _parseStmt();
      if (stmt is! ScEmptyStmt) body.add(stmt);
    }
    return ScBlockStmt(body);
  }

  ScStmt _parseImportDecl() {
    _matchKeyword('import');
    // Skip `import type ...`
    final isTypeOnly = _matchKeyword('type');
    _skipWs();
    if (_peek() == 0x27 || _peek() == 0x22) {
      final src = _parseStringLiteral();
      _consumeOptionalSemicolon();
      return isTypeOnly ? const ScEmptyStmt() : ScImportDecl(source: src);
    }
    String? defaultName;
    String? namespaceName;
    final named = <ScImportSpecifier>[];

    if (_matchSym('*')) {
      _matchKeyword('as');
      namespaceName = _parseIdent();
    } else if (_peek() == 0x7B) {
      named.addAll(_parseImportSpecifiers());
    } else {
      defaultName = _parseIdent();
      if (_matchSym(',')) {
        _skipWs();
        if (_matchSym('*')) {
          _matchKeyword('as');
          namespaceName = _parseIdent();
        } else if (_peek() == 0x7B) {
          named.addAll(_parseImportSpecifiers());
        }
      }
    }
    _matchKeyword('from');
    final source = _parseStringLiteral();
    _consumeOptionalSemicolon();
    if (isTypeOnly) return const ScEmptyStmt();
    return ScImportDecl(
      source: source,
      defaultName: defaultName,
      namespaceName: namespaceName,
      named: named,
    );
  }

  List<ScImportSpecifier> _parseImportSpecifiers() {
    _expectSym('{');
    final out = <ScImportSpecifier>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x7D) {
        _matchSym('}');
        break;
      }
      final isTypeItem = _matchKeyword('type');
      final imported = _parseIdent();
      var local = imported;
      if (_matchKeyword('as')) {
        local = _parseIdent();
      }
      if (!isTypeItem) {
        out.add(ScImportSpecifier(imported: imported, local: local));
      }
      if (!_matchSym(',')) {
        _expectSym('}');
        break;
      }
    }
    return out;
  }

  ScStmt _parseExportDecl() {
    _matchKeyword('export');
    if (_matchKeyword('type')) {
      // Skip `export type Foo = ...` or `export type { ... }`
      _skipWs();
      if (_peek() == 0x7B) {
        _skipBalancedBraces();
        if (_matchKeyword('from')) _parseStringLiteral();
        _consumeOptionalSemicolon();
        return const ScEmptyStmt();
      }
      _parseIdent();
      _skipOptionalGenericParams();
      if (_matchSym('=')) _skipTypeExpr(stopAtComma: false, stopAtAssign: false);
      _consumeOptionalSemicolon();
      return const ScEmptyStmt();
    }
    if (_matchKeyword('default')) {
      if (_peekKeyword('async')) {
        final saved = _pos;
        _matchKeyword('async');
        if (_peekKeyword('function')) {
          return ScExportDefaultDecl(_parseFuncDecl(isAsync: true, allowAnonymous: true));
        }
        _pos = saved;
      }
      if (_peekKeyword('function')) {
        return ScExportDefaultDecl(_parseFuncDecl(isAsync: false, allowAnonymous: true));
      }
      final expr = _parseExpr();
      _consumeOptionalSemicolon();
      return ScExportDefaultDecl(expr);
    }
    if (_peek() == 0x7B) {
      final specs = _parseImportSpecifiers();
      if (_matchKeyword('from')) _parseStringLiteral();
      _consumeOptionalSemicolon();
      return ScExportNamedDecl(specifiers: specs);
    }
    final inner = _parseStmt();
    if (inner is ScEmptyStmt) return const ScEmptyStmt();
    return ScExportNamedDecl(declaration: inner);
  }

  ScEnumDecl _parseEnumDecl() {
    _matchKeyword('enum');
    final name = _parseIdent();
    _expectSym('{');
    final members = <ScEnumMember>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x7D) {
        _matchSym('}');
        break;
      }
      final mName = _parsePropertyName();
      ScExpr? val;
      if (_matchSym('=')) {
        val = _parseAssignment();
      }
      members.add(ScEnumMember(name: mName, value: val));
      if (!_matchSym(',')) {
        _expectSym('}');
        break;
      }
    }
    return ScEnumDecl(name: name, members: members);
  }

  ScVarDecl _parseVarDecl({bool consumeSemi = true}) {
    final kind = _matchKeyword('const')
        ? 'const'
        : (_matchKeyword('let') ? 'let' : (_matchKeyword('var') ? 'var' : _fail('缺少变量声明关键字')));
    final decls = <ScVarDeclarator>[];
    while (true) {
      final pat = _parsePattern(allowDefault: false);
      _skipTypeAnnotation();
      ScExpr? init;
      if (_matchSym('=')) {
        init = _parseAssignment();
      }
      decls.add(ScVarDeclarator(pattern: pat, init: init));
      if (!_matchSym(',')) break;
    }
    if (consumeSemi) _consumeOptionalSemicolon();
    return ScVarDecl(kind: kind, declarations: decls);
  }

  ScPattern _parsePattern({bool allowDefault = true}) {
    _skipWs();
    ScPattern base;
    if (_peek() == 0x5B /* [ */) {
      _pos++;
      final els = <ScPattern?>[];
      String? restName;
      while (true) {
        _skipWs();
        if (_eof || _peek() == 0x5D) {
          _expectSym(']');
          break;
        }
        if (_matchSym(',')) {
          els.add(null);
          continue;
        }
        if (_matchSym('...')) {
          restName = _parseIdent();
          _skipTypeAnnotation();
          _matchSym(',');
          _expectSym(']');
          break;
        }
        els.add(_parsePattern());
        if (!_matchSym(',')) {
          _expectSym(']');
          break;
        }
      }
      ScExpr? def;
      if (allowDefault && _matchSym('=')) def = _parseAssignment();
      base = ScArrayPattern(els, restName: restName, defaultValue: def);
    } else if (_peek() == 0x7B /* { */) {
      _pos++;
      final props = <ScObjectPatternProp>[];
      String? restName;
      while (true) {
        _skipWs();
        if (_eof || _peek() == 0x7D) {
          _expectSym('}');
          break;
        }
        if (_matchSym('...')) {
          restName = _parseIdent();
          _skipTypeAnnotation();
          _matchSym(',');
          _expectSym('}');
          break;
        }
        final key = _parsePropertyName();
        ScPattern inner;
        if (_matchSym(':')) {
          inner = _parsePattern();
        } else {
          ScExpr? def;
          if (_matchSym('=')) def = _parseAssignment();
          inner = ScIdentPattern(key, defaultValue: def);
        }
        props.add(ScObjectPatternProp(key: key, pattern: inner));
        if (!_matchSym(',')) {
          _expectSym('}');
          break;
        }
      }
      ScExpr? def;
      if (allowDefault && _matchSym('=')) def = _parseAssignment();
      base = ScObjectPattern(props, restName: restName, defaultValue: def);
    } else {
      final name = _parseIdent();
      _skipWs();
      if (_peek() == 0x3F /* optional param `?` */) _pos++;
      _skipTypeAnnotation();
      ScExpr? def;
      if (allowDefault && _matchSym('=')) def = _parseAssignment();
      base = ScIdentPattern(name, defaultValue: def);
    }
    return base;
  }

  List<ScFuncParam> _parseFuncParams() {
    _expectSym('(');
    final params = <ScFuncParam>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x29) {
        _expectSym(')');
        break;
      }
      final isRest = _matchSym('...');
      final pat = _parsePattern(allowDefault: !isRest);
      _skipTypeAnnotation();
      params.add(ScFuncParam(pattern: pat, isRest: isRest));
      if (!_matchSym(',')) {
        _expectSym(')');
        break;
      }
    }
    return params;
  }

  ScFuncDecl _parseFuncDecl({required bool isAsync, bool allowAnonymous = false}) {
    _matchKeyword('function');
    _skipWs();
    final name = (!_eof && _isIdentStart(_peek()))
        ? _parseIdent()
        : (allowAnonymous ? 'default' : _fail('缺少函数名'));
    _skipOptionalGenericParams();
    final params = _parseFuncParams();
    _skipTypeAnnotation();
    final body = _parseBlockStmt();
    return ScFuncDecl(name: name, params: params, body: body, isAsync: isAsync);
  }

  ScIfStmt _parseIfStmt() {
    _matchKeyword('if');
    _expectSym('(');
    final test = _parseExpr();
    _expectSym(')');
    final cons = _parseStmt();
    ScStmt? alt;
    if (_matchKeyword('else')) {
      alt = _parseStmt();
    }
    return ScIfStmt(test: test, consequent: cons, alternate: alt);
  }

  ScWhileStmt _parseWhileStmt() {
    _matchKeyword('while');
    _expectSym('(');
    final test = _parseExpr();
    _expectSym(')');
    final body = _parseStmt();
    return ScWhileStmt(test: test, body: body);
  }

  ScDoWhileStmt _parseDoWhileStmt() {
    _matchKeyword('do');
    final body = _parseStmt();
    _matchKeyword('while');
    _expectSym('(');
    final test = _parseExpr();
    _expectSym(')');
    _consumeOptionalSemicolon();
    return ScDoWhileStmt(body: body, test: test);
  }

  ScStmt _parseForStmt() {
    _matchKeyword('for');
    _expectSym('(');
    _skipWs();
    if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
      final saved = _pos;
      final kind = _matchKeyword('const')
          ? 'const'
          : (_matchKeyword('let') ? 'let' : 'var');
      final pat = _parsePattern(allowDefault: false);
      _skipTypeAnnotation();
      if (_matchKeyword('of') || _matchKeyword('in')) {
        final isIn = _src.substring(_pos - 2, _pos) == 'in';
        final right = _parseExpr();
        _expectSym(')');
        final body = _parseStmt();
        return ScForOfInStmt(
          isIn: isIn,
          declKind: kind,
          left: pat,
          right: right,
          body: body,
        );
      }
      _pos = saved;
    }

    ScNode? init;
    if (_peek() != 0x3B) {
      if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
        init = _parseVarDecl(consumeSemi: false);
      } else {
        init = _parseExpr();
      }
    }
    _expectSym(';');
    ScExpr? test;
    _skipWs();
    if (_peek() != 0x3B) test = _parseExpr();
    _expectSym(';');
    ScExpr? update;
    _skipWs();
    if (_peek() != 0x29) update = _parseExpr();
    _expectSym(')');
    final body = _parseStmt();
    return ScForStmt(init: init, test: test, update: update, body: body);
  }

  ScSwitchStmt _parseSwitchStmt() {
    _matchKeyword('switch');
    _expectSym('(');
    final disc = _parseExpr();
    _expectSym(')');
    _expectSym('{');
    final cases = <ScSwitchCase>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x7D) {
        _expectSym('}');
        break;
      }
      ScExpr? test;
      if (_matchKeyword('case')) {
        test = _parseExpr();
        _expectSym(':');
      } else if (_matchKeyword('default')) {
        _expectSym(':');
      } else {
        _fail('switch 内应为 case 或 default');
      }
      final stmts = <ScStmt>[];
      while (true) {
        _skipWs();
        if (_eof || _peek() == 0x7D || _peekKeyword('case') || _peekKeyword('default')) {
          break;
        }
        final s = _parseStmt();
        if (s is! ScEmptyStmt) stmts.add(s);
      }
      cases.add(ScSwitchCase(test: test, consequent: stmts));
    }
    return ScSwitchStmt(discriminant: disc, cases: cases);
  }

  ScReturnStmt _parseReturnStmt() {
    _matchKeyword('return');
    if (_hasLineBreakBeforeNextToken()) {
      _consumeOptionalSemicolon();
      return const ScReturnStmt(null);
    }
    _skipWs();
    if (_eof || _peek() == 0x3B || _peek() == 0x7D) {
      _consumeOptionalSemicolon();
      return const ScReturnStmt(null);
    }
    final expr = _parseExpr();
    _consumeOptionalSemicolon();
    return ScReturnStmt(expr);
  }

  ScTryStmt _parseTryStmt() {
    _matchKeyword('try');
    final block = _parseBlockStmt();
    String? catchParam;
    ScBlockStmt? catchBlock;
    ScBlockStmt? finallyBlock;
    if (_matchKeyword('catch')) {
      if (_matchSym('(')) {
        catchParam = _parseIdent();
        _skipTypeAnnotation();
        _expectSym(')');
      }
      catchBlock = _parseBlockStmt();
    }
    if (_matchKeyword('finally')) {
      finallyBlock = _parseBlockStmt();
    }
    return ScTryStmt(
      block: block,
      catchParam: catchParam,
      catchBlock: catchBlock,
      finallyBlock: finallyBlock,
    );
  }

  // -------------------------------------------------------------------------
  // Expressions (Precedence Climbing)
  // -------------------------------------------------------------------------

  ScExpr _parseExpr() => _parseAssignment();

  ScExpr _parseAssignment() {
    final arrow = _tryParseArrowFunction();
    if (arrow != null) return arrow;

    final left = _parseConditional();
    _skipWs();
    for (final op in const ['??=', '||=', '&&=', '+=', '-=', '*=', '/=', '%=', '=']) {
      if (_startsWith(op)) {
        // Guard against `==`, `===`, `=>`
        if (op == '=' && (_startsWith('==') || _startsWith('=>'))) continue;
        _pos += op.length;
        final right = _parseAssignment();
        return ScAssignExpr(op, left, right);
      }
    }
    return left;
  }

  ScFuncExpr? _tryParseArrowFunction() {
    final saved = _pos;
    _skipWs();
    var isAsync = false;
    if (_matchKeyword('async')) {
      isAsync = true;
      _skipWs();
    }
    try {
      List<ScFuncParam> params;
      if (_peek() == 0x28 /* ( */) {
        params = _parseFuncParams();
        _skipTypeAnnotation();
      } else if (!_eof && _isIdentStart(_peek())) {
        final name = _parseIdent();
        params = [ScFuncParam(pattern: ScIdentPattern(name))];
      } else {
        _pos = saved;
        return null;
      }
      if (!_matchSym('=>')) {
        _pos = saved;
        return null;
      }
      _skipWs();
      final ScNode body = _peek() == 0x7B ? _parseBlockStmt() : _parseAssignment();
      return ScFuncExpr(params: params, body: body, isAsync: isAsync);
    } catch (_) {
      _pos = saved;
      return null;
    }
  }

  ScExpr _parseConditional() {
    final test = _parseNullishOr();
    _skipWs();
    if (_peek() == 0x3F /* ? */ && _peek(1) != 0x3F && _peek(1) != 0x2E) {
      _pos++;
      final cons = _parseAssignment();
      _expectSym(':');
      final alt = _parseAssignment();
      return ScConditionalExpr(test, cons, alt);
    }
    return test;
  }

  ScExpr _parseNullishOr() {
    var left = _parseLogicalAnd();
    while (true) {
      _skipWs();
      if (_startsWith('??') && !_startsWith('??=')) {
        _pos += 2;
        left = ScBinaryExpr('??', left, _parseLogicalAnd());
      } else if (_startsWith('||') && !_startsWith('||=')) {
        _pos += 2;
        left = ScBinaryExpr('||', left, _parseLogicalAnd());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseLogicalAnd() {
    var left = _parseEquality();
    while (true) {
      _skipWs();
      if (_startsWith('&&') && !_startsWith('&&=')) {
        _pos += 2;
        left = ScBinaryExpr('&&', left, _parseEquality());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseEquality() {
    var left = _parseRelational();
    while (true) {
      _skipWs();
      if (_startsWith('===')) {
        _pos += 3;
        left = ScBinaryExpr('===', left, _parseRelational());
      } else if (_startsWith('!==')) {
        _pos += 3;
        left = ScBinaryExpr('!==', left, _parseRelational());
      } else if (_startsWith('==')) {
        _pos += 2;
        left = ScBinaryExpr('==', left, _parseRelational());
      } else if (_startsWith('!=')) {
        _pos += 2;
        left = ScBinaryExpr('!=', left, _parseRelational());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseRelational() {
    var left = _parseAdditive();
    while (true) {
      _skipWs();
      if (_startsWith('<=')) {
        _pos += 2;
        left = ScBinaryExpr('<=', left, _parseAdditive());
      } else if (_startsWith('>=')) {
        _pos += 2;
        left = ScBinaryExpr('>=', left, _parseAdditive());
      } else if (_peek() == 0x3C /* < */) {
        _pos++;
        left = ScBinaryExpr('<', left, _parseAdditive());
      } else if (_peek() == 0x3E /* > */) {
        _pos++;
        left = ScBinaryExpr('>', left, _parseAdditive());
      } else if (_matchKeyword('in')) {
        left = ScBinaryExpr('in', left, _parseAdditive());
      } else if (_matchKeyword('instanceof')) {
        left = ScBinaryExpr('instanceof', left, _parseAdditive());
      } else if (_matchKeyword('as') || _matchKeyword('satisfies')) {
        _skipTypeExpr();
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseAdditive() {
    var left = _parseMultiplicative();
    while (true) {
      _skipWs();
      final c = _peek();
      if (c == 0x2B /* + */ && _peek(1) != 0x2B && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('+', left, _parseMultiplicative());
      } else if (c == 0x2D /* - */ && _peek(1) != 0x2D && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('-', left, _parseMultiplicative());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseMultiplicative() {
    var left = _parseExponent();
    while (true) {
      _skipWs();
      final c = _peek();
      if (c == 0x2A /* * */ && _peek(1) != 0x2A && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('*', left, _parseExponent());
      } else if (c == 0x2F /* / */ && _peek(1) != 0x3D && _peek(1) != 0x2F && _peek(1) != 0x2A) {
        _pos++;
        left = ScBinaryExpr('/', left, _parseExponent());
      } else if (c == 0x25 /* % */ && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('%', left, _parseExponent());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseExponent() {
    final left = _parseUnary();
    _skipWs();
    if (_startsWith('**')) {
      _pos += 2;
      return ScBinaryExpr('**', left, _parseExponent());
    }
    return left;
  }

  ScExpr _parseUnary() {
    _skipWs();
    if (_matchKeyword('await')) {
      return ScAwaitExpr(_parseUnary());
    }
    if (_matchKeyword('typeof')) {
      return ScUnaryExpr('typeof', _parseUnary());
    }
    if (_matchKeyword('void')) {
      return ScUnaryExpr('void', _parseUnary());
    }
    if (_matchKeyword('delete')) {
      return ScUnaryExpr('delete', _parseUnary());
    }
    if (_startsWith('++')) {
      _pos += 2;
      return ScUpdateExpr('++', _parseUnary(), prefix: true);
    }
    if (_startsWith('--')) {
      _pos += 2;
      return ScUpdateExpr('--', _parseUnary(), prefix: true);
    }
    final c = _peek();
    if (c == 0x21 /* ! */) {
      _pos++;
      return ScUnaryExpr('!', _parseUnary());
    }
    if (c == 0x2D /* - */ && _peek(1) != 0x2D) {
      _pos++;
      return ScUnaryExpr('-', _parseUnary());
    }
    if (c == 0x2B /* + */ && _peek(1) != 0x2B) {
      _pos++;
      return ScUnaryExpr('+', _parseUnary());
    }
    if (c == 0x7E /* ~ */) {
      _pos++;
      return ScUnaryExpr('~', _parseUnary());
    }
    return _parsePostfix();
  }

  ScExpr _parsePostfix() {
    var expr = _parseCallOrMember();
    while (true) {
      _skipWs();
      if (_startsWith('++')) {
        _pos += 2;
        expr = ScUpdateExpr('++', expr, prefix: false);
      } else if (_startsWith('--')) {
        _pos += 2;
        expr = ScUpdateExpr('--', expr, prefix: false);
      } else if (_peek() == 0x21 /* TS non-null `!` */ && _peek(1) != 0x3D) {
        _pos++;
      } else {
        break;
      }
    }
    return expr;
  }

  ScExpr _parseCallOrMember() {
    _skipWs();
    if (_matchKeyword('new')) {
      final callee = _parsePrimary();
      var target = callee;
      while (true) {
        _skipWs();
        if (_matchSym('.')) {
          final prop = _parseIdent();
          target = ScMemberExpr(object: target, property: ScLiteralExpr(prop));
        } else {
          break;
        }
      }
      _trySkipGenericCallTypeArgs();
      final args = _peek() == 0x28 ? _parseCallArgs() : const <ScCallArg>[];
      var expr = ScNewExpr(callee: target, args: args) as ScExpr;
      return _parseMemberAndCallSuffix(expr);
    }
    return _parseMemberAndCallSuffix(_parsePrimary());
  }

  ScExpr _parseMemberAndCallSuffix(ScExpr initial) {
    var expr = initial;
    while (true) {
      _skipWs();
      if (_startsWith('?.')) {
        _pos += 2;
        _skipWs();
        if (_peek() == 0x28 /* ?.( */) {
          expr = ScCallExpr(callee: expr, args: _parseCallArgs(), optional: true);
        } else if (_peek() == 0x5B /* ?.[ */) {
          _pos++;
          final prop = _parseExpr();
          _expectSym(']');
          expr = ScMemberExpr(object: expr, property: prop, computed: true, optional: true);
        } else {
          final prop = _parseIdent();
          expr = ScMemberExpr(object: expr, property: ScLiteralExpr(prop), optional: true);
        }
      } else if (_peek() == 0x2E /* . */ && !_startsWith('...')) {
        _pos++;
        final prop = _parseIdent();
        expr = ScMemberExpr(object: expr, property: ScLiteralExpr(prop));
      } else if (_peek() == 0x5B /* [ */) {
        _pos++;
        final prop = _parseExpr();
        _expectSym(']');
        expr = ScMemberExpr(object: expr, property: prop, computed: true);
      } else if (_peek() == 0x3C && _trySkipGenericCallTypeArgs()) {
        expr = ScCallExpr(callee: expr, args: _parseCallArgs());
      } else if (_peek() == 0x28 /* ( */) {
        expr = ScCallExpr(callee: expr, args: _parseCallArgs());
      } else {
        break;
      }
    }
    return expr;
  }

  List<ScCallArg> _parseCallArgs() {
    _expectSym('(');
    final args = <ScCallArg>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x29) {
        _expectSym(')');
        break;
      }
      final isSpread = _matchSym('...');
      final arg = _parseAssignment();
      args.add(ScCallArg(arg, isSpread: isSpread));
      if (!_matchSym(',')) {
        _expectSym(')');
        break;
      }
    }
    return args;
  }

  ScExpr _parsePrimary() {
    _skipWs();
    if (_eof) _fail('意外的源码结束');

    final c = _peek();

    // JSX Element or Fragment
    if (c == 0x3C /* < */) {
      return _parseJsxElement();
    }
    // Grouping `(expr)`
    if (c == 0x28 /* ( */) {
      _pos++;
      final inner = _parseExpr();
      _expectSym(')');
      return inner;
    }
    // Array literal `[...]`
    if (c == 0x5B /* [ */) {
      return _parseArrayLiteral();
    }
    // Object literal `{...}`
    if (c == 0x7B /* { */) {
      return _parseObjectLiteral();
    }
    // String literal
    if (c == 0x27 || c == 0x22) {
      return ScLiteralExpr(_parseStringLiteral());
    }
    // Template literal `` `...` ``
    if (c == 0x60 /* ` */) {
      return _parseTemplateLiteral();
    }
    // Regex literal `/.../`
    if (c == 0x2F /* / */) {
      return _parseRegexLiteral();
    }
    // Number literal
    if (_isDigit(c) || (c == 0x2E && _isDigit(_peek(1)))) {
      return ScLiteralExpr(_parseNumberLiteral());
    }
    // Function expression
    if (_peekKeyword('async')) {
      final saved = _pos;
      _matchKeyword('async');
      if (_peekKeyword('function')) {
        return _parseFuncExpr(isAsync: true);
      }
      _pos = saved;
    }
    if (_peekKeyword('function')) {
      return _parseFuncExpr(isAsync: false);
    }

    // Keywords & identifiers
    if (_matchKeyword('true')) return const ScLiteralExpr(true);
    if (_matchKeyword('false')) return const ScLiteralExpr(false);
    if (_matchKeyword('null')) return const ScLiteralExpr(null);
    if (_matchKeyword('undefined')) return const ScLiteralExpr(null);

    if (_isIdentStart(c)) {
      return ScIdentExpr(_parseIdent());
    }

    _fail('无法解析的语法标记 "${_src[_pos]}"');
  }

  ScFuncExpr _parseFuncExpr({required bool isAsync}) {
    _matchKeyword('function');
    _skipWs();
    String? name;
    if (!_eof && _isIdentStart(_peek())) {
      name = _parseIdent();
    }
    _skipOptionalGenericParams();
    final params = _parseFuncParams();
    _skipTypeAnnotation();
    final body = _parseBlockStmt();
    return ScFuncExpr(name: name, params: params, body: body, isAsync: isAsync);
  }

  ScArrayExpr _parseArrayLiteral() {
    _expectSym('[');
    final entries = <ScArrayEntry>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x5D) {
        _expectSym(']');
        break;
      }
      if (_matchSym(',')) {
        entries.add(const ScArrayEntry(ScLiteralExpr(null)));
        continue;
      }
      final isSpread = _matchSym('...');
      final expr = _parseAssignment();
      entries.add(ScArrayEntry(expr, isSpread: isSpread));
      if (!_matchSym(',')) {
        _expectSym(']');
        break;
      }
    }
    return ScArrayExpr(entries);
  }

  ScObjectExpr _parseObjectLiteral() {
    _expectSym('{');
    final entries = <ScObjectEntry>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x7D) {
        _expectSym('}');
        break;
      }
      if (_matchSym('...')) {
        final spread = _parseAssignment();
        entries.add(ScObjectEntry(value: spread, isSpread: true));
      } else if (_peek() == 0x5B /* computed [key]: val */) {
        _pos++;
        final keyExpr = _parseExpr();
        _expectSym(']');
        _expectSym(':');
        final val = _parseAssignment();
        entries.add(ScObjectEntry(keyExpr: keyExpr, value: val));
      } else {
        final isAsyncMethod = _peekKeyword('async') && () {
          final s = _pos;
          _matchKeyword('async');
          _skipWs();
          final looksLikeMethod = _isIdentStart(_peek());
          _pos = s;
          return looksLikeMethod;
        }();
        if (isAsyncMethod) _matchKeyword('async');
        final key = _parsePropertyName();
        _skipWs();
        if (_peek() == 0x28 /* shorthand method foo() {} */) {
          final params = _parseFuncParams();
          _skipTypeAnnotation();
          final body = _parseBlockStmt();
          entries.add(
            ScObjectEntry(
              staticKey: key,
              value: ScFuncExpr(name: key, params: params, body: body, isAsync: isAsyncMethod),
            ),
          );
        } else if (_matchSym(':')) {
          final val = _parseAssignment();
          entries.add(ScObjectEntry(staticKey: key, value: val));
        } else {
          // Shorthand `{ count }` -> `{ count: count }`
          entries.add(ScObjectEntry(staticKey: key, value: ScIdentExpr(key)));
        }
      }
      if (!_matchSym(',')) {
        _expectSym('}');
        break;
      }
    }
    return ScObjectExpr(entries);
  }

  String _parseStringLiteral() {
    _skipWs();
    final quote = _peek();
    if (quote != 0x27 && quote != 0x22) _fail('缺少字符串引号');
    _pos++;
    final sb = StringBuffer();
    while (!_eof) {
      final c = _src.codeUnitAt(_pos++);
      if (c == quote) return sb.toString();
      if (c == 0x5C /* \ */ && !_eof) {
        sb.write(_readEscape());
      } else {
        sb.writeCharCode(c);
      }
    }
    _fail('字符串未正确闭合');
  }

  String _readEscape() {
    final e = _src.codeUnitAt(_pos++);
    switch (e) {
      case 0x6E: // n
        return '\n';
      case 0x72: // r
        return '\r';
      case 0x74: // t
        return '\t';
      case 0x5C: // \
        return '\\';
      case 0x27: // '
        return "'";
      case 0x22: // "
        return '"';
      case 0x60: // `
        return '`';
      case 0x24: // $
        return r'$';
      case 0x75: // u
        if (_peek() == 0x7B) {
          _pos++;
          final start = _pos;
          while (!_eof && _peek() != 0x7D) {
            _pos++;
          }
          final hex = _src.substring(start, _pos);
          if (!_eof) _pos++;
          final code = int.tryParse(hex, radix: 16);
          return code != null ? String.fromCharCode(code) : '';
        }
        if (_pos + 4 <= _len) {
          final hex = _src.substring(_pos, _pos + 4);
          _pos += 4;
          final code = int.tryParse(hex, radix: 16);
          return code != null ? String.fromCharCode(code) : '';
        }
        return 'u';
      default:
        return String.fromCharCode(e);
    }
  }

  ScTemplateLiteralExpr _parseTemplateLiteral() {
    _expectSym('`');
    final parts = <ScTemplatePart>[];
    final sb = StringBuffer();
    while (!_eof) {
      final c = _src.codeUnitAt(_pos);
      if (c == 0x60 /* ` */) {
        _pos++;
        if (sb.isNotEmpty) parts.add(ScTemplatePart(text: sb.toString()));
        return ScTemplateLiteralExpr(parts);
      }
      if (c == 0x5C /* \ */ && _pos + 1 < _len) {
        _pos++;
        sb.write(_readEscape());
        continue;
      }
      if (c == 0x24 /* $ */ && _pos + 1 < _len && _src.codeUnitAt(_pos + 1) == 0x7B /* { */) {
        if (sb.isNotEmpty) {
          parts.add(ScTemplatePart(text: sb.toString()));
          sb.clear();
        }
        _pos += 2;
        final expr = _parseExpr();
        _expectSym('}');
        parts.add(ScTemplatePart(expr: expr));
        continue;
      }
      sb.writeCharCode(c);
      _pos++;
    }
    _fail('模板字符串未正确闭合');
  }

  ScRegexLiteralExpr _parseRegexLiteral() {
    _expectSym('/');
    final sb = StringBuffer();
    var inClass = false;
    while (!_eof) {
      final c = _src.codeUnitAt(_pos++);
      if (c == 0x5C /* \ */ && !_eof) {
        sb.writeCharCode(c);
        sb.writeCharCode(_src.codeUnitAt(_pos++));
        continue;
      }
      if (c == 0x5B) inClass = true;
      if (c == 0x5D) inClass = false;
      if (c == 0x2F && !inClass) break;
      sb.writeCharCode(c);
    }
    final flagStart = _pos;
    while (!_eof && _isIdentStart(_peek())) {
      _pos++;
    }
    return ScRegexLiteralExpr(sb.toString(), _src.substring(flagStart, _pos));
  }

  num _parseNumberLiteral() {
    _skipWs();
    final start = _pos;
    if (_startsWith('0x') || _startsWith('0X')) {
      _pos += 2;
      while (!_eof && RegExp(r'[0-9a-fA-F_]').hasMatch(_src[_pos])) {
        _pos++;
      }
      final raw = _src.substring(start + 2, _pos).replaceAll('_', '');
      return int.tryParse(raw, radix: 16) ?? 0;
    }
    while (!_eof && (_isDigit(_peek()) || _peek() == 0x5F)) {
      _pos++;
    }
    var isFloat = false;
    if (_peek() == 0x2E && _isDigit(_peek(1))) {
      isFloat = true;
      _pos++;
      while (!_eof && (_isDigit(_peek()) || _peek() == 0x5F)) {
        _pos++;
      }
    }
    if (_peek() == 0x65 || _peek() == 0x45) {
      isFloat = true;
      _pos++;
      if (_peek() == 0x2B || _peek() == 0x2D) _pos++;
      while (!_eof && _isDigit(_peek())) {
        _pos++;
      }
    }
    final clean = _src.substring(start, _pos).replaceAll('_', '');
    if (!isFloat) {
      final iv = int.tryParse(clean);
      if (iv != null) return iv;
    }
    return double.tryParse(clean) ?? 0;
  }

  // -------------------------------------------------------------------------
  // JSX / TSX Parsing
  // -------------------------------------------------------------------------

  ScJsxElementExpr _parseJsxElement() {
    _expectSym('<');
    // Fragment shorthand `<> ... </>`
    if (_peek() == 0x3E /* > */) {
      _pos++;
      final children = _parseJsxChildren('');
      return ScJsxElementExpr(
        tagName: '',
        attributes: const [],
        children: children,
        isFragment: true,
      );
    }

    final tagBuf = StringBuffer(_parseIdent());
    while (_peek() == 0x2E /* . */ || _peek() == 0x2D /* - */) {
      final sep = _src[_pos++];
      tagBuf.write(sep);
      tagBuf.write(_parseIdent());
    }
    final tagName = tagBuf.toString();

    final attrs = <ScJsxAttr>[];
    while (true) {
      _skipWs();
      if (_eof) _fail('JSX 标签 <$tagName> 未闭合');
      if (_startsWith('/>')) {
        _pos += 2;
        return ScJsxElementExpr(tagName: tagName, attributes: attrs, children: const []);
      }
      if (_peek() == 0x3E /* > */) {
        _pos++;
        break;
      }
      if (_peek() == 0x7B /* {...spread} */) {
        _pos++;
        _skipWs();
        if (_matchSym('...')) {
          final spread = _parseExpr();
          _expectSym('}');
          attrs.add(ScJsxAttr(spreadExpr: spread));
          continue;
        }
        _fail('JSX 属性大括号内应为展开语法 {...props}');
      }
      final attrNameBuf = StringBuffer(_parseIdent());
      while (_peek() == 0x2D /* - */ || _peek() == 0x3A /* : */) {
        attrNameBuf.write(_src[_pos++]);
        attrNameBuf.write(_parseIdent());
      }
      final attrName = attrNameBuf.toString();
      _skipWs();
      ScExpr? val;
      if (_matchSym('=')) {
        _skipWs();
        final vc = _peek();
        if (vc == 0x27 || vc == 0x22) {
          val = ScLiteralExpr(_parseStringLiteral());
        } else if (vc == 0x7B /* {expr} */) {
          _pos++;
          val = _parseExpr();
          _expectSym('}');
        } else if (vc == 0x3C /* <Jsx /> */) {
          val = _parseJsxElement();
        } else {
          _fail('JSX 属性 "$attrName" 需要字符串或 {表达式}');
        }
      }
      attrs.add(ScJsxAttr(name: attrName, value: val));
    }

    final children = _parseJsxChildren(tagName);
    return ScJsxElementExpr(tagName: tagName, attributes: attrs, children: children);
  }

  List<ScExpr> _parseJsxChildren(String openTag) {
    final children = <ScExpr>[];
    final textBuf = StringBuffer();

    void flushText() {
      if (textBuf.isEmpty) return;
      final cleaned = _cleanJsxText(textBuf.toString());
      textBuf.clear();
      if (cleaned.isNotEmpty) {
        children.add(ScLiteralExpr(cleaned));
      }
    }

    while (!_eof) {
      if (_startsWith('</')) {
        flushText();
        _pos += 2;
        if (openTag.isEmpty) {
          _expectSym('>');
          return children;
        }
        final closeBuf = StringBuffer(_parseIdent());
        while (_peek() == 0x2E || _peek() == 0x2D) {
          closeBuf.write(_src[_pos++]);
          closeBuf.write(_parseIdent());
        }
        final closeTag = closeBuf.toString();
        if (closeTag != openTag) {
          _fail('JSX 闭合标签 </$closeTag> 与开启标签 <$openTag> 不匹配');
        }
        _expectSym('>');
        return children;
      }
      final c = _peek();
      if (c == 0x3C /* < */) {
        flushText();
        children.add(_parseJsxElement());
        continue;
      }
      if (c == 0x7B /* { */) {
        flushText();
        _pos++;
        _skipWs();
        if (_peek() == 0x7D /* empty comment `{/* ... */}` */) {
          _pos++;
          continue;
        }
        children.add(_parseExpr());
        _expectSym('}');
        continue;
      }
      textBuf.writeCharCode(c);
      _pos++;
    }
    _fail('JSX 标签 <${openTag.isEmpty ? 'Fragment' : openTag}> 缺少闭合标签');
  }

  static String _cleanJsxText(String raw) {
    if (!raw.contains('\n') && !raw.contains('\r')) {
      return raw.replaceAll('&nbsp;', ' ').replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&');
    }
    final lines = raw.replaceAll('\r\n', '\n').split('\n');
    final out = <String>[];
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (i > 0) line = line.trimLeft();
      if (i < lines.length - 1) line = line.trimRight();
      if (line.isNotEmpty) out.add(line);
    }
    return out
        .join(' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&');
  }
}
