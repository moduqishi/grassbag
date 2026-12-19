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

class _ScriptingRecursionLimitError extends ScriptingSyntaxError {
  const _ScriptingRecursionLimitError(super.message, {super.line, super.column});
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
    this.offset = 0,
    this.defaultName,
    this.namespaceName,
    this.named = const [],
  });
  final String source;
  final int offset;
  final String? defaultName;
  final String? namespaceName;
  final List<ScImportSpecifier> named;
}

class ScExportDefaultDecl extends ScStmt {
  const ScExportDefaultDecl(this.declaration);
  final ScNode declaration; // ScFuncDecl or ScExpr
}

class ScExportNamedDecl extends ScStmt {
  const ScExportNamedDecl({
    this.declaration,
    this.specifiers = const [],
    this.offset = 0,
    this.source,
  });
  final ScStmt? declaration;
  final List<ScImportSpecifier> specifiers;
  final int offset;
  final String? source;
}

class ScExportAllDecl extends ScStmt {
  const ScExportAllDecl({required this.source, this.alias, this.offset = 0});
  final int offset;
  final String source;
  final String? alias;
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
  const ScFuncParam({
    required this.pattern,
    this.isRest = false,
    this.isParameterProperty = false,
  });
  final ScPattern pattern;
  final bool isRest;
  final bool isParameterProperty;
}

class ScFuncDecl extends ScStmt {
  const ScFuncDecl({
    required this.name,
    required this.params,
    required this.body,
    this.isAsync = false,
    this.isGenerator = false,
  });
  final String name;
  final List<ScFuncParam> params;
  final ScBlockStmt body;
  final bool isAsync;
  final bool isGenerator;
}

class ScNamespaceDecl extends ScStmt {
  const ScNamespaceDecl({
    required this.path,
    required this.body,
  });
  final List<String> path;
  final List<ScStmt> body;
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

class ScClassField {
  const ScClassField({
    required this.name,
    this.init,
    this.isStatic = false,
    this.decorators = const [],
  });
  final String name;
  final ScExpr? init;
  final bool isStatic;
  final List<ScExpr> decorators;
}

class ScClassMethod {
  const ScClassMethod({
    required this.name,
    required this.params,
    required this.body,
    this.isStatic = false,
    this.isAsync = false,
    this.isGenerator = false,
    this.kind = 'method', // constructor | method | get | set
    this.decorators = const [],
  });
  final String name;
  final List<ScFuncParam> params;
  final ScBlockStmt body;
  final bool isStatic;
  final bool isAsync;
  final bool isGenerator;
  final String kind;
  final List<ScExpr> decorators;
}

class ScClassStaticItem {
  const ScClassStaticItem.field(this.field) : block = null;
  const ScClassStaticItem.block(this.block) : field = null;
  final ScClassField? field;
  final ScBlockStmt? block;
}

class ScClassDecl extends ScStmt {
  const ScClassDecl({
    required this.name,
    this.superClass,
    this.fields = const [],
    this.methods = const [],
    this.staticItems = const [],
    this.decorators = const [],
  });
  final String name;
  final ScExpr? superClass;
  final List<ScClassField> fields;
  final List<ScClassMethod> methods;
  final List<ScClassStaticItem> staticItems;
  final List<ScExpr> decorators;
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
    this.isAwait = false,
  });
  final bool isIn; // true = for..in, false = for..of
  final String? declKind;
  final ScPattern left;
  final ScExpr right;
  final ScStmt body;
  final bool isAwait;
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
  const ScBreakStmt([this.label]);
  final String? label;
}

class ScContinueStmt extends ScStmt {
  const ScContinueStmt([this.label]);
  final String? label;
}

class ScLabeledStmt extends ScStmt {
  const ScLabeledStmt(this.label, this.body);
  final String label;
  final ScStmt body;
}

class ScThrowStmt extends ScStmt {
  const ScThrowStmt(this.argument);
  final ScExpr argument;
}

class ScTryStmt extends ScStmt {
  const ScTryStmt({
    required this.block,
    this.catchParam,
    this.catchPattern,
    this.catchBlock,
    this.finallyBlock,
  });
  final ScBlockStmt block;
  final String? catchParam;
  final ScPattern? catchPattern;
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
  const ScObjectEntry({
    this.keyExpr,
    this.staticKey,
    required this.value,
    this.isSpread = false,
    this.kind = 'value', // value | get | set
  });
  final ScExpr? keyExpr;
  final String? staticKey;
  final ScExpr value;
  final bool isSpread;
  final String kind;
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
    this.isGenerator = false,
  });
  final String? name;
  final List<ScFuncParam> params;
  final ScNode body; // ScBlockStmt or ScExpr
  final bool isAsync;
  final bool isGenerator;
}

class ScYieldExpr extends ScExpr {
  const ScYieldExpr({this.argument, this.delegate = false});
  final ScExpr? argument;
  final bool delegate;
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

class ScSequenceExpr extends ScExpr {
  const ScSequenceExpr(this.expressions);
  final List<ScExpr> expressions;
}

class ScClassExpr extends ScExpr {
  const ScClassExpr(this.decl);
  final ScClassDecl decl;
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

  static const int maxRecursionDepth = 96;

  final String _src;
  final int _len;
  int _pos = 0;
  int _recursionDepth = 0;
  // A failed arrow-parameter probe can recursively read default expressions twice.
  // Remember negative parenthesized probes, not the AST or user source, so nested
  // assignments in bundled JS do not branch exponentially. Limit hostile inputs.
  final _notArrow = <int>{};
  late int _remaining = 100000 + _len * 160;
  late final List<int> _starts = [
    0,
    for (var i = 0; i < _len; i++)
      if (_src.codeUnitAt(i) == 10) i + 1
  ];

  static ScProgram parse(String source) {
    final p = ScriptingParser(source);
    return p._parseProgram();
  }

  T _enterDepth<T>(T Function() body) {
    if (++_recursionDepth > maxRecursionDepth) {
      _recursionDepth--;
      final lc = _lineCol();
      throw _ScriptingRecursionLimitError(
        '语法嵌套层级超过安全上限 ($maxRecursionDepth)',
        line: lc.line,
        column: lc.col,
      );
    }
    try {
      return body();
    } finally {
      _recursionDepth--;
    }
  }

  ({int line, int col}) _lineCol([int? at]) {
    final target = (at ?? _pos).clamp(0, _len);
    var lo = 0;
    var hi = _starts.length;
    while (lo + 1 < hi) {
      final mid = (lo + hi) >> 1;
      if (_starts[mid] <= target) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (line: lo + 1, col: target - _starts[lo] + 1);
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
    if (--_remaining < 0) _fail('语法分支过于复杂，建议拆分模块');
    if (_pos == 0 && _startsWith('#!')) {
      while (_pos < _len && _src.codeUnitAt(_pos) != 0x0A) {
        _pos++;
      }
    }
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

  static const Set<String> _tsPrimitiveTypeNames = <String>{
    'string',
    'number',
    'boolean',
    'any',
    'unknown',
    'never',
    'void',
    'null',
    'undefined',
    'object',
    'symbol',
    'bigint',
    'const',
  };

  void _skipTemplateLiteralText() => _enterDepth(() {
    if (_peek() != 0x60 /* ` */) return;
    _pos++;
    while (!_eof) {
      final c = _src.codeUnitAt(_pos++);
      if (c == 0x5C /* \ */ && !_eof) {
        _pos++;
        continue;
      }
      if (c == 0x60 /* ` */) return;
      if (c == 0x24 /* $ */ && !_eof && _src.codeUnitAt(_pos) == 0x7B /* { */) {
        _pos++;
        var depth = 1;
        while (!_eof && depth > 0) {
          final ic = _src.codeUnitAt(_pos);
          if (ic == 0x27 || ic == 0x22) {
            _parseStringLiteral();
            continue;
          }
          if (ic == 0x60) {
            _skipTemplateLiteralText();
            continue;
          }
          if (ic == 0x7B) depth++;
          if (ic == 0x7D) depth--;
          _pos++;
        }
      }
    }
  });

  void _skipTypeAnnotation({bool stopAtArrow = false}) {
    _skipWs();
    if (!_matchSym(':')) return;
    _skipTypeExpr(stopAtArrow: stopAtArrow);
  }

  void _skipTypeExpr({
    bool stopAtComma = true,
    bool stopAtAssign = true,
    bool stopAtArrow = false,
    bool stopAtExprOp = false,
  }) {
    _skipWs();
    var angle = 0;
    var paren = 0;
    var brace = 0;
    var bracket = 0;
    var expectTypeAtom = true;
    String? lastIdent;
    var lastClosedGroup = false;
    var lastClosedAngle = false;

    while (!_eof) {
      _skipWs();
      if (_eof) break;
      final c = _peek();

      // Terminate type expression at depth 0
      if (angle == 0 && paren == 0 && brace == 0 && bracket == 0) {
        if (c == 0x3B /* ; */ || c == 0x29 /* ) */ || c == 0x5D /* ] */ || c == 0x7D /* } */) {
          break;
        }
        if (stopAtComma && c == 0x2C /* , */) break;
        // Logical / equality operators ALWAYS terminate a type at depth 0
        if (_startsWith('&&') ||
            _startsWith('||') ||
            _startsWith('??') ||
            _startsWith('===') ||
            _startsWith('!==') ||
            _startsWith('==') ||
            _startsWith('!=')) {
          break;
        }
        if (stopAtAssign && c == 0x3D /* = */ && _peek(1) != 0x3E /* => */) break;
        if (!expectTypeAtom) {
          if (c == 0x7B /* { */) break; // function / block body `{`
          if (c == 0x28 /* ( */ && !lastClosedAngle) break; // parens continue generic fn type `<T>(...) => ...`
          if (c == 0x27 || c == 0x22 || c == 0x60 || _isDigit(c)) break;
          if (stopAtArrow && _startsWith('=>')) break;
          // Expression operators NEVER continue a type when an atom was already parsed
          if (c == 0x2B /* + */ ||
              c == 0x2D /* - */ ||
              c == 0x2A /* * */ ||
              c == 0x2F /* / */ ||
              c == 0x25 /* % */ ||
              c == 0x5E /* ^ */ ||
              c == 0x7E /* ~ */ ||
              c == 0x21 /* ! */) {
            break;
          }
          if (stopAtExprOp && (c == 0x3F /* ? */ || c == 0x3A /* : */)) {
            break;
          }
          if (stopAtExprOp && c == 0x3C /* < */) {
            if (lastClosedGroup || (lastIdent != null && _tsPrimitiveTypeNames.contains(lastIdent))) {
              break;
            }
          }
          if (_isIdentStart(c)) {
            final saved = _pos;
            final w = _parseIdent();
            if (w == 'is' ||
                w == 'extends' ||
                w == 'keyof' ||
                w == 'typeof' ||
                w == 'readonly' ||
                w == 'asserts' ||
                w == 'infer' ||
                w == 'unique') {
              expectTypeAtom = true;
              lastIdent = null;
              lastClosedGroup = false;
              continue;
            }
            _pos = saved;
            break;
          }
        }
      }

      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        expectTypeAtom = false;
        lastIdent = null;
        lastClosedGroup = true;
        continue;
      }
      if (c == 0x60 /* `template literal type` */) {
        _skipTemplateLiteralText();
        expectTypeAtom = false;
        lastIdent = null;
        lastClosedGroup = true;
        continue;
      }
      if (c == 0x3C /* < */) {
        angle++;
        _pos++;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (c == 0x3E /* > */) {
        if (angle > 0) {
          angle--;
          _pos++;
          expectTypeAtom = false;
          lastIdent = null;
          lastClosedGroup = true;
          lastClosedAngle = angle == 0;
          continue;
        }
        break;
      }
      if (c == 0x28 /* ( */) {
        paren++;
        _pos++;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        lastClosedAngle = false;
        continue;
      }
      if (c == 0x29 /* ) */) {
        if (paren > 0) {
          paren--;
          _pos++;
          expectTypeAtom = false;
          lastIdent = null;
          lastClosedGroup = true;
          continue;
        }
        break;
      }
      if (c == 0x7B /* { */) {
        brace++;
        _pos++;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (c == 0x7D /* } */) {
        if (brace > 0) {
          brace--;
          _pos++;
          expectTypeAtom = false;
          lastIdent = null;
          lastClosedGroup = true;
          continue;
        }
        break;
      }
      if (c == 0x5B /* [ */) {
        bracket++;
        _pos++;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (c == 0x5D /* ] */) {
        if (bracket > 0) {
          bracket--;
          _pos++;
          expectTypeAtom = false;
          lastIdent = null;
          lastClosedGroup = true;
          continue;
        }
        break;
      }
      if (_startsWith('=>')) {
        _pos += 2;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (c == 0x7C /* | */ || c == 0x26 /* & */ || c == 0x2E /* . */) {
        if (c == 0x2E && _startsWith('...')) {
          _pos += 3;
        } else {
          _pos++;
        }
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (c == 0x3F /* ? */ || c == 0x3A /* : */ || c == 0x2C /* , */) {
        _pos++;
        expectTypeAtom = true;
        lastIdent = null;
        lastClosedGroup = false;
        continue;
      }
      if (_isIdentStart(c)) {
        final start = _pos;
        _pos++;
        while (!_eof && _isIdentPart(_peek())) {
          _pos++;
        }
        final word = _src.substring(start, _pos);
        if (word == 'keyof' ||
            word == 'typeof' ||
            word == 'readonly' ||
            word == 'infer' ||
            word == 'unique' ||
            word == 'asserts' ||
            word == 'new') {
          expectTypeAtom = true;
          lastIdent = null;
        } else {
          expectTypeAtom = false;
          lastIdent = word;
        }
        lastClosedGroup = false;
        continue;
      }
      if (_isDigit(c)) {
        _pos++;
        while (!_eof && (_isIdentPart(_peek()) || _peek() == 0x2E)) {
          _pos++;
        }
        expectTypeAtom = false;
        lastIdent = null;
        lastClosedGroup = true;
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
    var angle = 1;
    var paren = 0;
    var brace = 0;
    var bracket = 0;
    while (!_eof && angle > 0) {
      _skipWs();
      if (_eof) break;
      final c = _peek();
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      if (c == 0x60) {
        _skipTemplateLiteralText();
        continue;
      }
      if (c == 0x3B && brace == 0 && paren == 0 && bracket == 0) {
        _pos = saved;
        return;
      }
      if (c == 0x3C) {
        angle++;
      } else if (c == 0x3E) {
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
          return;
        }
      } else if (c == 0x7B) {
        brace++;
      } else if (c == 0x7D) {
        brace--;
        if (brace < 0) {
          _pos = saved;
          return;
        }
      } else if (c == 0x5B) {
        bracket++;
      } else if (c == 0x5D) {
        bracket--;
        if (bracket < 0) {
          _pos = saved;
          return;
        }
      }
      _pos++;
    }
    if (angle != 0) _pos = saved;
  }

  /// Speculatively skips TS generic call arguments (`useState<Todo[]>([])`, multi-line,
  /// or tagged templates `` fn<T>`...` ``) ONLY when followed by `(` or `` ` ``.
  bool _trySkipGenericCallTypeArgs() {
    _skipWs();
    if (_peek() != 0x3C) return false;
    final saved = _pos;
    _pos++;
    var angle = 1;
    var paren = 0;
    var brace = 0;
    var bracket = 0;
    var ternaryDepth = 0;
    while (!_eof && angle > 0) {
      _skipWs();
      if (_eof) break;
      final c = _peek();
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      if (c == 0x60) {
        _skipTemplateLiteralText();
        continue;
      }
      if (brace == 0 && paren == 0 && bracket == 0) {
        if (c == 0x3B /* ; */ ||
            c == 0x2B /* + */ ||
            c == 0x2A /* * */ ||
            c == 0x2F /* / */ ||
            c == 0x25 /* % */ ||
            c == 0x7E /* ~ */ ||
            c == 0x5E /* ^ */ ||
            c == 0x21 /* ! */ ||
            _startsWith('&&') ||
            _startsWith('||') ||
            _startsWith('==') ||
            _startsWith('!=') ||
            _startsWith('+=') ||
            _startsWith('-=') ||
            _startsWith('*=') ||
            _startsWith('/=')) {
          _pos = saved;
          return false;
        }
        if (c == 0x3F /* ? */) {
          ternaryDepth++;
        } else if (c == 0x3A /* : */) {
          ternaryDepth--;
          if (ternaryDepth < 0) {
            _pos = saved;
            return false;
          }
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
    if (angle != 0 || ternaryDepth != 0) {
      _pos = saved;
      return false;
    }
    _skipWs();
    if (_peek() == 0x28 /* ( */ || _peek() == 0x60 /* tagged template ` */) {
      return true;
    }
    _pos = saved;
    return false;
  }

  void _skipBalancedBraces() => _skipBalanced('{', '}');

  void _skipBalanced(String open, String close) {
    final openCode = open.codeUnitAt(0);
    final closeCode = close.codeUnitAt(0);
    _expectSym(open);
    var depth = 1;
    while (!_eof && depth > 0) {
      _skipWs();
      if (_eof) break;
      final c = _peek();
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      if (c == 0x60) {
        _skipTemplateLiteralText();
        continue;
      }
      if (c == openCode) depth++;
      if (c == closeCode) depth--;
      _pos++;
    }
  }

  List<ScExpr> _parseDecorators() {
    final decorators = <ScExpr>[];
    _skipWs();
    while (_peek() == 0x40 /* @ */) {
      _pos++;
      _skipWs();
      ScExpr expr = ScIdentExpr(_parseIdent());
      while (_matchSym('.')) {
        expr = ScMemberExpr(object: expr, property: ScLiteralExpr(_parseIdent()));
      }
      _skipWs();
      if (_peek() == 0x28 /* ( */) {
        expr = ScCallExpr(callee: expr, args: _parseCallArgs());
      }
      decorators.add(expr);
      _skipWs();
    }
    return decorators;
  }

  // -------------------------------------------------------------------------
  // Statements
  // -------------------------------------------------------------------------

  ScProgram _parseProgram() {
    // Skip optional Unix shebang (`#!/usr/bin/env tsx`)
    if (_pos == 0 && _startsWith('#!')) {
      while (!_eof && _src.codeUnitAt(_pos) != 0x0A) {
        _pos++;
      }
    }
    final stmts = <ScStmt>[];
    while (true) {
      _skipWs();
      if (_eof) break;
      final stmt = _parseStmt();
      if (stmt is! ScEmptyStmt) stmts.add(stmt);
    }
    return ScProgram(stmts);
  }

  ScStmt _parseStmt() => _enterDepth(_parseStmtInner);

  ScStmt _parseStmtInner() {
    _skipWs();
    if (_eof) return const ScEmptyStmt();
    if (_peek() == 0x3B) {
      _pos++;
      return const ScEmptyStmt();
    }
    if (_peek() == 0x7B) return _parseBlockStmt();
    if (_peek() == 0x40 /* TS decorator @foo or @foo(...) */) {
      final decorators = _parseDecorators();
      if (_peekKeyword('export')) {
        return _parseExportDecl(leadingDecorators: decorators);
      }
      if (_peekKeyword('abstract')) {
        final saved = _pos;
        _matchKeyword('abstract');
        if (!_hasLineBreakBeforeNextToken() && _peekKeyword('class')) {
          return _parseClassDecl(decorators: decorators);
        }
        _pos = saved;
      }
      if (_peekKeyword('class')) {
        return _parseClassDecl(decorators: decorators);
      }
      return _parseStmt();
    }
    if (_peekKeyword('declare')) {
      final saved = _pos;
      _matchKeyword('declare');
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          _pos = saved;
          _skipDeclareStmt();
          return const ScEmptyStmt();
        }
      }
      _pos = saved;
    }
    if (_peekKeyword('namespace')) {
      final saved = _pos;
      _matchKeyword('namespace');
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          final nsPath = <String>[_parseIdent()];
          while (_matchSym('.')) {
            nsPath.add(_parseIdent());
          }
          _skipWs();
          if (_peek() == 0x7B) {
            final block = _parseBlockStmt();
            _consumeOptionalSemicolon();
            return ScNamespaceDecl(path: nsPath, body: block.body);
          }
        }
      }
      _pos = saved;
    }
    if (_peekKeyword('import')) {
      final saved = _pos;
      _matchKeyword('import');
      _skipWs();
      if (_peek() == 0x2E /* import.meta */ || _peek() == 0x28 /* dynamic import(...) */) {
        _pos = saved;
      } else {
        _pos = saved;
        return _parseImportDecl();
      }
    }
    if (_peekKeyword('export')) return _parseExportDecl();
    if (_peekKeyword('interface')) {
      final saved = _pos;
      _matchKeyword('interface');
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          _parseIdent();
          _skipOptionalGenericParams();
          if (_matchKeyword('extends')) {
            var angle = 0;
            var paren = 0;
            var bracket = 0;
            while (!_eof) {
              _skipWs();
              if (_eof) break;
              final ch = _peek();
              if (ch == 0x27 || ch == 0x22) {
                _parseStringLiteral();
                continue;
              }
              if (ch == 0x60) {
                _skipTemplateLiteralText();
                continue;
              }
              if (ch == 0x7B && angle == 0 && paren == 0 && bracket == 0) break;
              if (ch == 0x3C) angle++;
              if (ch == 0x3E && angle > 0) angle--;
              if (ch == 0x28) paren++;
              if (ch == 0x29 && paren > 0) paren--;
              if (ch == 0x5B) bracket++;
              if (ch == 0x5D && bracket > 0) bracket--;
              _pos++;
            }
          }
          if (_peek() == 0x7B) {
            _skipBalancedBraces();
            return const ScEmptyStmt();
          }
        }
      }
      _pos = saved;
    }
    if (_peekKeyword('type')) {
      final saved = _pos;
      _matchKeyword('type');
      if (!_hasLineBreakBeforeNextToken()) {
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
      }
      _pos = saved;
    }
    if (_peekKeyword('const')) {
      final saved = _pos;
      _matchKeyword('const');
      if (!_hasLineBreakBeforeNextToken() && _peekKeyword('enum')) {
        return _parseEnumDecl();
      }
      _pos = saved;
    }
    if (_peekKeyword('enum')) return _parseEnumDecl();
    if (_peekKeyword('abstract')) {
      final saved = _pos;
      _matchKeyword('abstract');
      if (!_hasLineBreakBeforeNextToken() && _peekKeyword('class')) {
        return _parseClassDecl();
      }
      _pos = saved;
    }
    if (_peekKeyword('class')) return _parseClassDecl();
    if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
      return _parseVarDecl();
    }
    if (_peekKeyword('async')) {
      final saved = _pos;
      _matchKeyword('async');
      if (!_hasLineBreakBeforeNextToken() && _peekKeyword('function')) {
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
      String? label;
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          label = _parseIdent();
        }
      }
      _consumeOptionalSemicolon();
      return ScBreakStmt(label);
    }
    if (_peekKeyword('continue')) {
      _matchKeyword('continue');
      String? label;
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          label = _parseIdent();
        }
      }
      _consumeOptionalSemicolon();
      return ScContinueStmt(label);
    }
    if (_peekKeyword('throw')) {
      _matchKeyword('throw');
      final arg = _parseSequenceExpr();
      _consumeOptionalSemicolon();
      return ScThrowStmt(arg);
    }
    if (_peekKeyword('try')) return _parseTryStmt();

    // Optional labeled statement (`outer: for (...)`)
    if (_isIdentStart(_peek())) {
      final saved = _pos;
      final label = _parseIdent();
      _skipWs();
      if (_peek() == 0x3A /* : */) {
        _pos++;
        return ScLabeledStmt(label, _parseStmt());
      }
      _pos = saved;
    }

    final expr = _parseSequenceExpr();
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
    final offset = _pos;
    _matchKeyword('import');
    // Skip `import type ...` (but NOT `import type from './mod'` or `import type, { x } from './mod'`)
    var isTypeOnly = false;
    if (_peekKeyword('type')) {
      final saved = _pos;
      _matchKeyword('type');
      _skipWs();
      if (!_peekKeyword('from') && _peek() != 0x2C /* , */) {
        isTypeOnly = true;
      } else {
        _pos = saved;
      }
    }
    _skipWs();
    if (_peek() == 0x27 || _peek() == 0x22) {
      final src = _parseStringLiteral();
      _consumeOptionalSemicolon();
      return isTypeOnly ? const ScEmptyStmt() : ScImportDecl(source: src, offset: offset);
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
    if (_matchKeyword('with') || _matchKeyword('assert')) {
      _skipWs();
      if (_peek() == 0x7B) _skipBalancedBraces();
    }
    _consumeOptionalSemicolon();
    if (isTypeOnly) return const ScEmptyStmt();
    return ScImportDecl(
      offset: offset,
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
      // `import { type Foo }` vs `import { type, value }` vs `import { type as kind }`
      var isTypeItem = false;
      if (_peekKeyword('type')) {
        final saved = _pos;
        _matchKeyword('type');
        _skipWs();
        if (!_eof && _isIdentStart(_peek())) {
          if (_peekKeyword('as')) {
            final afterAs = _pos;
            _matchKeyword('as');
            if (_peekKeyword('as')) {
              // `type as as local`
              isTypeItem = true;
              _pos = afterAs;
            } else {
              // `type as local` (value named `type` aliased to `local`)
              _pos = saved;
            }
          } else {
            isTypeItem = true;
          }
        } else {
          _pos = saved;
        }
      }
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

  ScStmt _parseExportDecl({List<ScExpr> leadingDecorators = const []}) {
    final offset = _pos;
    _matchKeyword('export');
    if (_matchKeyword('type')) {
      // Skip `export type Foo = ...`, `export type { ... }`, `export type * from '...'`
      _skipWs();
      if (_matchSym('*')) {
        if (_matchKeyword('as')) _parseIdent();
        if (_matchKeyword('from')) _parseStringLiteral();
        _consumeOptionalSemicolon();
        return const ScEmptyStmt();
      }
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
      final defaultDecorators = <ScExpr>[...leadingDecorators, ..._parseDecorators()];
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
      if (_peekKeyword('interface')) {
        _matchKeyword('interface');
        if (!_eof && _isIdentStart(_peek())) _parseIdent();
        _skipOptionalGenericParams();
        if (_matchKeyword('extends')) {
          var angle = 0;
          var paren = 0;
          var bracket = 0;
          while (!_eof) {
            _skipWs();
            if (_eof) break;
            final ch = _peek();
            if (ch == 0x27 || ch == 0x22) {
              _parseStringLiteral();
              continue;
            }
            if (ch == 0x7B && angle == 0 && paren == 0 && bracket == 0) break;
            if (ch == 0x3C) angle++;
            if (ch == 0x3E && angle > 0) angle--;
            if (ch == 0x28) paren++;
            if (ch == 0x29 && paren > 0) paren--;
            if (ch == 0x5B) bracket++;
            if (ch == 0x5D && bracket > 0) bracket--;
            _pos++;
          }
        }
        if (_peek() == 0x7B) _skipBalancedBraces();
        return const ScEmptyStmt();
      }
      if (_peekKeyword('abstract')) {
        final saved = _pos;
        _matchKeyword('abstract');
        if (_peekKeyword('class')) {
          return ScExportDefaultDecl(
            _parseClassDecl(allowAnonymous: true, decorators: defaultDecorators),
          );
        }
        _pos = saved;
      }
      if (_peekKeyword('class')) {
        return ScExportDefaultDecl(
          _parseClassDecl(allowAnonymous: true, decorators: defaultDecorators),
        );
      }
      final expr = _parseExpr();
      _consumeOptionalSemicolon();
      return ScExportDefaultDecl(expr);
    }
    if (_matchSym('*')) {
      String? alias;
      if (_matchKeyword('as')) {
        alias = _parseIdent();
      }
      _matchKeyword('from');
      final source = _parseStringLiteral();
      _consumeOptionalSemicolon();
      return ScExportAllDecl(source: source, alias: alias, offset: offset);
    }
    if (_peek() == 0x7B) {
      final specs = _parseImportSpecifiers();
      String? source;
      if (_matchKeyword('from')) source = _parseStringLiteral();
      _consumeOptionalSemicolon();
      return ScExportNamedDecl(specifiers: specs, source: source, offset: offset);
    }
    final trailingDecorators = leadingDecorators.isEmpty
        ? _parseDecorators()
        : <ScExpr>[...leadingDecorators, ..._parseDecorators()];
    if (trailingDecorators.isNotEmpty) {
      if (_peekKeyword('abstract')) {
        final saved = _pos;
        _matchKeyword('abstract');
        if (!_hasLineBreakBeforeNextToken() && _peekKeyword('class')) {
          return ScExportNamedDecl(
            declaration: _parseClassDecl(decorators: trailingDecorators),
            offset: offset,
          );
        }
        _pos = saved;
      }
      if (_peekKeyword('class')) {
        return ScExportNamedDecl(
          declaration: _parseClassDecl(decorators: trailingDecorators),
          offset: offset,
        );
      }
    }
    final inner = _parseStmt();
    if (inner is ScEmptyStmt) return const ScEmptyStmt();
    return ScExportNamedDecl(declaration: inner, offset: offset);
  }

  void _skipDeclareStmt() {
    _matchKeyword('declare');
    _skipWs();
    if (_matchKeyword('global') || _matchKeyword('module') || _matchKeyword('namespace')) {
      _skipWs();
      if (_peek() == 0x27 || _peek() == 0x22) {
        _parseStringLiteral();
      } else if (!_eof && _isIdentStart(_peek())) {
        _parseIdent();
        while (_matchSym('.')) {
          _parseIdent();
        }
      }
      _skipWs();
      if (_peek() == 0x7B) _skipBalancedBraces();
      _consumeOptionalSemicolon();
      return;
    }
    if (_peekKeyword('interface') ||
        _peekKeyword('type') ||
        _peekKeyword('enum') ||
        _peekKeyword('class') ||
        _peekKeyword('abstract') ||
        _peekKeyword('function') ||
        _peekKeyword('async')) {
      _parseStmt();
      return;
    }
    if (_matchKeyword('const')) {
      if (_peekKeyword('enum')) {
        _parseEnumDecl();
        _consumeOptionalSemicolon();
        return;
      }
      if (!_eof && _isIdentStart(_peek())) {
        _parseIdent();
        _skipTypeAnnotation();
        _consumeOptionalSemicolon();
        return;
      }
    }
    if (_matchKeyword('let') || _matchKeyword('var')) {
      if (!_eof && _isIdentStart(_peek())) {
        _parseIdent();
        _skipTypeAnnotation();
        _consumeOptionalSemicolon();
        return;
      }
    }
    while (!_eof) {
      if (_hasLineBreakBeforeNextToken()) break;
      _skipWs();
      if (_eof) break;
      final c = _peek();
      if (c == 0x3B /* ; */) {
        _pos++;
        break;
      }
      if (c == 0x7B /* { */) {
        _skipBalancedBraces();
        _consumeOptionalSemicolon();
        break;
      }
      if (c == 0x27 || c == 0x22) {
        _parseStringLiteral();
        continue;
      }
      _pos++;
    }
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

  ScClassDecl _parseClassDecl({
    bool allowAnonymous = false,
    List<ScExpr> decorators = const [],
  }) {
    _matchKeyword('class');
    _skipWs();
    final name = (!_eof &&
            _isIdentStart(_peek()) &&
            !_peekKeyword('extends') &&
            !_peekKeyword('implements'))
        ? _parseIdent()
        : (allowAnonymous ? 'default' : _fail('缺少类名'));
    _skipOptionalGenericParams();

    ScExpr? superClass;
    if (_matchKeyword('extends')) {
      ScExpr expr = ScIdentExpr(_parseIdent());
      while (_matchSym('.')) {
        expr = ScMemberExpr(object: expr, property: ScLiteralExpr(_parseIdent()));
      }
      _skipOptionalGenericParams();
      superClass = expr;
    }

    if (_matchKeyword('implements')) {
      var angle = 0;
      var paren = 0;
      var bracket = 0;
      while (!_eof) {
        _skipWs();
        if (_eof) break;
        final ch = _peek();
        if (ch == 0x27 || ch == 0x22) {
          _parseStringLiteral();
          continue;
        }
        if (ch == 0x60) {
          _skipTemplateLiteralText();
          continue;
        }
        if (ch == 0x7B && angle == 0 && paren == 0 && bracket == 0) break;
        if (ch == 0x3C) angle++;
        if (ch == 0x3E && angle > 0) angle--;
        if (ch == 0x28) paren++;
        if (ch == 0x29 && paren > 0) paren--;
        if (ch == 0x5B) bracket++;
        if (ch == 0x5D && bracket > 0) bracket--;
        _pos++;
      }
    }

    _expectSym('{');
    final fields = <ScClassField>[];
    final methods = <ScClassMethod>[];
    final staticItems = <ScClassStaticItem>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x7D) {
        _expectSym('}');
        break;
      }
      if (_peek() == 0x3B) {
        _pos++;
        continue;
      }
      final memberDecorators = _parseDecorators();
      if (_peek() == 0x7D) {
        _expectSym('}');
        break;
      }

      var isStatic = false;
      var isAsync = false;
      var isGenerator = false;
      var isPrivate = false;
      var kind = 'method';

      // Skip TS visibility & modifier keywords (only when followed by a member name/token)
      bool matchClassModifier(String kw, {bool allowBrace = false}) {
        if (!_peekKeyword(kw)) return false;
        final s = _pos;
        _matchKeyword(kw);
        _skipWs();
        final next = _peek();
        if (next == 0x28 /* ( */ ||
            next == 0x3C /* < generic method literally named get<T>() / set<T>() */ ||
            next == 0x3D /* = */ ||
            next == 0x3A /* : */ ||
            next == 0x3B /* ; */ ||
            next == 0x3F /* ? */ ||
            next == 0x21 /* ! */ ||
            next == 0x7D /* } */ ||
            (!allowBrace && next == 0x7B)) {
          _pos = s;
          return false;
        }
        return true;
      }

      while (true) {
        if (matchClassModifier('public') ||
            matchClassModifier('private') ||
            matchClassModifier('protected') ||
            matchClassModifier('readonly') ||
            matchClassModifier('override') ||
            matchClassModifier('declare') ||
            matchClassModifier('abstract')) {
          continue;
        }
        if (matchClassModifier('static', allowBrace: true)) {
          isStatic = true;
          continue;
        }
        if (matchClassModifier('async')) {
          isAsync = true;
          continue;
        }
        if (matchClassModifier('get')) {
          kind = 'get';
          continue;
        }
        if (matchClassModifier('set')) {
          kind = 'set';
          continue;
        }
        break;
      }

      _skipWs();
      // ES2022 `static { ... }` block
      if (isStatic && _peek() == 0x7B) {
        final staticBlock = _parseBlockStmt();
        staticItems.add(ScClassStaticItem.block(staticBlock));
        continue;
      }
      if (_peek() == 0x2A /* generator method `*foo()` */) {
        isGenerator = true;
        _pos++;
        _skipWs();
      }
      if (_peek() == 0x23 /* private `#field` */) {
        isPrivate = true;
        _pos++;
      }
      String memberName;
      if (_peek() == 0x5B /* computed `[expr]` member/method OR TS index signature `[k: string]: T` */) {
        final bracketStart = _pos;
        _pos++;
        _skipWs();
        // Check for TS index signature `[key: string]: ValueType;`
        var isIndexSig = false;
        if (!_eof && _isIdentStart(_peek())) {
          final afterBracket = _pos;
          _parseIdent();
          _skipWs();
          if (_peek() == 0x3A /* : */) {
            isIndexSig = true;
            _skipTypeAnnotation();
            _expectSym(']');
            _skipTypeAnnotation();
            _consumeOptionalSemicolon();
          } else {
            _pos = afterBracket;
          }
        }
        if (isIndexSig) continue;
        _pos = bracketStart + 1;
        _parseSequenceExpr();
        _expectSym(']');
        memberName = '__computed__';
      } else {
        memberName = _parsePropertyName();
        if (isPrivate) memberName = '#$memberName';
      }
      _skipWs();
      if (_peek() == 0x3F || _peek() == 0x21 /* TS optional `?` or definite `!` */) {
        _pos++;
      }
      _skipOptionalGenericParams();
      _skipWs();

      if (_peek() == 0x28 /* method / constructor / get / set */) {
        final params = _parseClassFuncParams();
        _skipTypeAnnotation();
        if (_peek() == 0x7B) {
          final body = _parseBlockStmt();
          final resolvedKind = memberName == 'constructor' ? 'constructor' : kind;
          methods.add(
            ScClassMethod(
              name: memberName,
              params: params,
              body: body,
              isStatic: isStatic,
              isAsync: isAsync,
              isGenerator: isGenerator,
              kind: resolvedKind,
              decorators: memberDecorators,
            ),
          );
        } else {
          // Ambient / overload signature without body
          _consumeOptionalSemicolon();
        }
      } else {
        _skipTypeAnnotation();
        ScExpr? init;
        if (_matchSym('=')) {
          init = _parseAssignment();
        }
        _consumeOptionalSemicolon();
        final field = ScClassField(
          name: memberName,
          init: init,
          isStatic: isStatic,
          decorators: memberDecorators,
        );
        fields.add(field);
        if (isStatic) {
          staticItems.add(ScClassStaticItem.field(field));
        }
      }
    }

    return ScClassDecl(
      name: name,
      superClass: superClass,
      fields: fields,
      methods: methods,
      staticItems: staticItems,
      decorators: decorators,
    );
  }

  /// Like [_parseFuncParams], also handles TS constructor parameter properties (`public`/`private`/`readonly`).
  List<ScFuncParam> _parseClassFuncParams() {
    _expectSym('(');
    final params = <ScFuncParam>[];
    while (true) {
      _skipWs();
      if (_eof || _peek() == 0x29) {
        _expectSym(')');
        break;
      }
      _parseDecorators();
      var isParamProp = false;
      while (_matchKeyword('public') ||
          _matchKeyword('private') ||
          _matchKeyword('protected') ||
          _matchKeyword('readonly') ||
          _matchKeyword('override')) {
        isParamProp = true;
      }
      final isRest = _matchSym('...');
      final pat = _parsePattern(allowDefault: !isRest);
      _skipTypeAnnotation();
      final isExplicitThis = params.isEmpty && !isRest && pat is ScIdentPattern && pat.name == 'this';
      if (!isExplicitThis) {
        params.add(ScFuncParam(pattern: pat, isRest: isRest, isParameterProperty: isParamProp));
      }
      if (!_matchSym(',')) {
        _expectSym(')');
        break;
      }
    }
    return params;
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

  ScPattern _parsePattern({bool allowDefault = true}) =>
      _enterDepth(() => _parsePatternInner(allowDefault: allowDefault));

  ScPattern _parsePatternInner({bool allowDefault = true}) {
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
      _skipWs();
      if (_peek() == 0x3F || _peek() == 0x21 /* optional `?` or definite `!` */) _pos++;
      _skipTypeAnnotation();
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
        String key;
        if (_peek() == 0x5B /* computed `[k]: v` */) {
          _pos++;
          final kExpr = _parseExpr();
          _expectSym(']');
          key = kExpr is ScLiteralExpr ? kExpr.value.toString() : '';
        } else {
          key = _parsePropertyName();
        }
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
      _skipWs();
      if (_peek() == 0x3F || _peek() == 0x21 /* optional `?` or definite `!` */) _pos++;
      _skipTypeAnnotation();
      ScExpr? def;
      if (allowDefault && _matchSym('=')) def = _parseAssignment();
      base = ScObjectPattern(props, restName: restName, defaultValue: def);
    } else {
      final name = _parseIdent();
      _skipWs();
      if (_peek() == 0x3F || _peek() == 0x21 /* optional `?` or definite `!` */) _pos++;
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
      _parseDecorators();
      final isRest = _matchSym('...');
      final pat = _parsePattern(allowDefault: !isRest);
      _skipTypeAnnotation();
      final isExplicitThis = params.isEmpty && !isRest && pat is ScIdentPattern && pat.name == 'this';
      if (!isExplicitThis) {
        params.add(ScFuncParam(pattern: pat, isRest: isRest));
      }
      if (!_matchSym(',')) {
        _expectSym(')');
        break;
      }
    }
    return params;
  }

  ScStmt _parseFuncDecl({required bool isAsync, bool allowAnonymous = false}) {
    _matchKeyword('function');
    _skipWs();
    var isGenerator = false;
    if (_peek() == 0x2A /* generator `function*` */) {
      isGenerator = true;
      _pos++;
      _skipWs();
    }
    final name = (!_eof && _isIdentStart(_peek()))
        ? _parseIdent()
        : (allowAnonymous ? 'default' : _fail('缺少函数名'));
    _skipOptionalGenericParams();
    final params = _parseFuncParams();
    _skipTypeAnnotation();
    _skipWs();
    if (_peek() != 0x7B) {
      // TypeScript function overload signature without body
      _consumeOptionalSemicolon();
      return const ScEmptyStmt();
    }
    final body = _parseBlockStmt();
    return ScFuncDecl(
      name: name,
      params: params,
      body: body,
      isAsync: isAsync,
      isGenerator: isGenerator,
    );
  }

  ScIfStmt _parseIfStmt() {
    _matchKeyword('if');
    _expectSym('(');
    final test = _parseSequenceExpr();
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
    final test = _parseSequenceExpr();
    _expectSym(')');
    final body = _parseStmt();
    return ScWhileStmt(test: test, body: body);
  }

  ScDoWhileStmt _parseDoWhileStmt() {
    _matchKeyword('do');
    final body = _parseStmt();
    _matchKeyword('while');
    _expectSym('(');
    final test = _parseSequenceExpr();
    _expectSym(')');
    _consumeOptionalSemicolon();
    return ScDoWhileStmt(body: body, test: test);
  }

  ScStmt _parseForStmt() {
    _matchKeyword('for');
    final isAwait = _matchKeyword('await'); // ES2018 `for await (const x of ...)`
    _expectSym('(');
    _skipWs();
    if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
      final saved = _pos;
      final kind = _matchKeyword('const')
          ? 'const'
          : (_matchKeyword('let')
              ? 'let'
              : (_matchKeyword('var') ? 'var' : 'var'));
      final pat = _parsePattern(allowDefault: false);
      _skipTypeAnnotation();
      if (_matchKeyword('of') || _matchKeyword('in')) {
        final isIn = _src.substring(_pos - 2, _pos) == 'in';
        final right = _parseSequenceExpr();
        _expectSym(')');
        final body = _parseStmt();
        return ScForOfInStmt(
          isIn: isIn,
          declKind: kind,
          left: pat,
          right: right,
          body: body,
          isAwait: isAwait,
        );
      }
      _pos = saved;
    } else if (_peek() != 0x3B) {
      // Bare `for (x of list)` / `for (k in obj)` without decl keyword
      final saved = _pos;
      try {
        final pat = _parsePattern(allowDefault: false);
        if (_matchKeyword('of') || _matchKeyword('in')) {
          final isIn = _src.substring(_pos - 2, _pos) == 'in';
          final right = _parseSequenceExpr();
          _expectSym(')');
          final body = _parseStmt();
          return ScForOfInStmt(
            isIn: isIn,
            declKind: null,
            left: pat,
            right: right,
            body: body,
            isAwait: isAwait,
          );
        }
      } on _ScriptingRecursionLimitError {
        rethrow;
      } catch (_) {}
      _pos = saved;
    }

    ScNode? init;
    if (_peek() != 0x3B) {
      if (_peekKeyword('const') || _peekKeyword('let') || _peekKeyword('var')) {
        init = _parseVarDecl(consumeSemi: false);
      } else {
        init = _parseSequenceExpr();
      }
    }
    _expectSym(';');
    ScExpr? test;
    _skipWs();
    if (_peek() != 0x3B) test = _parseSequenceExpr();
    _expectSym(';');
    ScExpr? update;
    _skipWs();
    if (_peek() != 0x29) update = _parseSequenceExpr();
    _expectSym(')');
    final body = _parseStmt();
    return ScForStmt(init: init, test: test, update: update, body: body);
  }

  ScSwitchStmt _parseSwitchStmt() {
    _matchKeyword('switch');
    _expectSym('(');
    final disc = _parseSequenceExpr();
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
        test = _parseSequenceExpr();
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
    final expr = _parseSequenceExpr();
    _consumeOptionalSemicolon();
    return ScReturnStmt(expr);
  }

  ScTryStmt _parseTryStmt() {
    _matchKeyword('try');
    final block = _parseBlockStmt();
    String? catchParam;
    ScPattern? catchPattern;
    ScBlockStmt? catchBlock;
    ScBlockStmt? finallyBlock;
    if (_matchKeyword('catch')) {
      if (_matchSym('(')) {
        final pat = _parsePattern(allowDefault: false);
        _skipTypeAnnotation();
        _expectSym(')');
        if (pat is ScIdentPattern) {
          catchParam = pat.name;
        } else {
          catchPattern = pat;
        }
      }
      catchBlock = _parseBlockStmt();
    }
    if (_matchKeyword('finally')) {
      finallyBlock = _parseBlockStmt();
    }
    return ScTryStmt(
      block: block,
      catchParam: catchParam,
      catchPattern: catchPattern,
      catchBlock: catchBlock,
      finallyBlock: finallyBlock,
    );
  }

  // -------------------------------------------------------------------------
  // Expressions (Precedence Climbing)
  // -------------------------------------------------------------------------

  ScExpr _parseExpr() => _parseAssignment();

  ScExpr _parseSequenceExpr() {
    final first = _parseAssignment();
    _skipWs();
    if (_peek() != 0x2C /* , */) return first;
    final list = <ScExpr>[first];
    while (_matchSym(',')) {
      list.add(_parseAssignment());
    }
    return ScSequenceExpr(list);
  }

  ScExpr _parseAssignment() => _enterDepth(_parseAssignmentInner);

  ScExpr _parseAssignmentInner() {
    _skipWs();
    final start = _pos;
    if (!_notArrow.contains(start)) {
      final arrow = _tryParseArrowFunction();
      if (arrow != null) return arrow;
      if (_peek() == 0x28) _notArrow.add(start);
    }

    final left = _parseConditional();
    _skipWs();
    for (final op in const [
      '>>>=',
      '??=',
      '||=',
      '&&=',
      '**=',
      '<<=',
      '>>=',
      '+=',
      '-=',
      '*=',
      '/=',
      '%=',
      '&=',
      '|=',
      '^=',
      '=',
    ]) {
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
    if (_peekKeyword('async')) {
      final afterAsyncSave = _pos;
      _matchKeyword('async');
      if (!_hasLineBreakBeforeNextToken()) {
        _skipWs();
        if (!_startsWith('=>')) {
          isAsync = true;
        } else {
          _pos = afterAsyncSave;
        }
      } else {
        _pos = afterAsyncSave;
      }
    }
    List<ScFuncParam> params;
    try {
      // Support TS generic arrow function `<T,>(x: T) => ...` or `<T extends Foo>(x: T) => ...`
      if (_peek() == 0x3C /* < */) {
        if (!_trySkipGenericCallTypeArgs()) {
          _pos = saved;
          return null;
        }
      }
      if (_peek() == 0x28 /* ( */) {
        params = _parseFuncParams();
        _skipTypeAnnotation(stopAtArrow: true);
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
    } on _ScriptingRecursionLimitError {
      rethrow;
    } catch (_) {
      _pos = saved;
      return null;
    }
    // Committed past `=>`: parse body OUTSIDE speculative try/catch so real errors in
    // arrow bodies are NEVER swallowed or misreported as `缺少符号 ")"` on the arrow header!
    _skipWs();
    final ScNode body = _peek() == 0x7B ? _parseBlockStmt() : _parseAssignment();
    return ScFuncExpr(params: params, body: body, isAsync: isAsync);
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
    var left = _parseBitwiseOr();
    while (true) {
      _skipWs();
      if (_startsWith('&&') && !_startsWith('&&=')) {
        _pos += 2;
        left = ScBinaryExpr('&&', left, _parseBitwiseOr());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseBitwiseOr() {
    var left = _parseBitwiseXor();
    while (true) {
      _skipWs();
      if (_peek() == 0x7C /* | */ && _peek(1) != 0x7C && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('|', left, _parseBitwiseXor());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseBitwiseXor() {
    var left = _parseBitwiseAnd();
    while (true) {
      _skipWs();
      if (_peek() == 0x5E /* ^ */ && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('^', left, _parseBitwiseAnd());
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseBitwiseAnd() {
    var left = _parseEquality();
    while (true) {
      _skipWs();
      if (_peek() == 0x26 /* & */ && _peek(1) != 0x26 && _peek(1) != 0x3D) {
        _pos++;
        left = ScBinaryExpr('&', left, _parseEquality());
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
    var left = _parseShift();
    while (true) {
      _skipWs();
      if (_startsWith('<=')) {
        _pos += 2;
        left = ScBinaryExpr('<=', left, _parseShift());
      } else if (_startsWith('>=')) {
        _pos += 2;
        left = ScBinaryExpr('>=', left, _parseShift());
      } else if (_peek() == 0x3C /* < */ && _peek(1) != 0x3C) {
        _pos++;
        left = ScBinaryExpr('<', left, _parseShift());
      } else if (_peek() == 0x3E /* > */ && _peek(1) != 0x3E) {
        _pos++;
        left = ScBinaryExpr('>', left, _parseShift());
      } else if (_matchKeyword('in')) {
        left = ScBinaryExpr('in', left, _parseShift());
      } else if (_matchKeyword('instanceof')) {
        left = ScBinaryExpr('instanceof', left, _parseShift());
      } else if (_matchKeyword('as') || _matchKeyword('satisfies')) {
        _skipTypeExpr(
          stopAtComma: true,
          stopAtAssign: true,
          stopAtArrow: false,
          stopAtExprOp: true,
        );
      } else {
        break;
      }
    }
    return left;
  }

  ScExpr _parseShift() {
    var left = _parseAdditive();
    while (true) {
      _skipWs();
      if (_startsWith('>>>') && !_startsWith('>>>=')) {
        _pos += 3;
        left = ScBinaryExpr('>>>', left, _parseAdditive());
      } else if (_startsWith('>>') && !_startsWith('>>=') && !_startsWith('>>>')) {
        _pos += 2;
        left = ScBinaryExpr('>>', left, _parseAdditive());
      } else if (_startsWith('<<') && !_startsWith('<<=')) {
        _pos += 2;
        left = ScBinaryExpr('<<', left, _parseAdditive());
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
    if (_startsWith('**') && !_startsWith('**=')) {
      _pos += 2;
      return ScBinaryExpr('**', left, _enterDepth(_parseExponent));
    }
    return left;
  }

  ScExpr _parseUnary() {
    _skipWs();
    if (_matchKeyword('await')) {
      return ScAwaitExpr(_enterDepth(_parseUnary));
    }
    if (_matchKeyword('yield')) {
      final delegate = !_hasLineBreakBeforeNextToken() && _matchSym('*');
      if (!delegate &&
          (_hasLineBreakBeforeNextToken() ||
              _peek() == 0x3B ||
              _peek() == 0x7D ||
              _peek() == 0x29 ||
              _peek() == 0x5D ||
              _peek() == 0x2C)) {
        return const ScYieldExpr();
      }
      return ScYieldExpr(argument: _parseAssignment(), delegate: delegate);
    }
    if (_matchKeyword('typeof')) {
      return ScUnaryExpr('typeof', _enterDepth(_parseUnary));
    }
    if (_matchKeyword('void')) {
      return ScUnaryExpr('void', _enterDepth(_parseUnary));
    }
    if (_matchKeyword('delete')) {
      return ScUnaryExpr('delete', _enterDepth(_parseUnary));
    }
    if (_startsWith('++')) {
      _pos += 2;
      return ScUpdateExpr('++', _enterDepth(_parseUnary), prefix: true);
    }
    if (_startsWith('--')) {
      _pos += 2;
      return ScUpdateExpr('--', _enterDepth(_parseUnary), prefix: true);
    }
    final c = _peek();
    if (c == 0x21 /* ! */) {
      _pos++;
      return ScUnaryExpr('!', _enterDepth(_parseUnary));
    }
    if (c == 0x2D /* - */ && _peek(1) != 0x2D) {
      _pos++;
      return ScUnaryExpr('-', _enterDepth(_parseUnary));
    }
    if (c == 0x2B /* + */ && _peek(1) != 0x2B) {
      _pos++;
      return ScUnaryExpr('+', _enterDepth(_parseUnary));
    }
    if (c == 0x7E /* ~ */) {
      _pos++;
      return ScUnaryExpr('~', _enterDepth(_parseUnary));
    }
    return _parsePostfix();
  }

  ScExpr _parsePostfix() {
    var expr = _parseCallOrMember();
    while (true) {
      if (_hasLineBreakBeforeNextToken()) break;
      final beforeWs = _pos;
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
        _pos = beforeWs;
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
        } else if (_peek() == 0x5B /* new obj[key](...) */) {
          _pos++;
          final prop = _parseSequenceExpr();
          _expectSym(']');
          target = ScMemberExpr(object: target, property: prop, computed: true);
        } else if (_peek() == 0x21 && _peek(1) != 0x3D) {
          _pos++;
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
      final beforeWs = _pos;
      final hadLineBreak = _hasLineBreakBeforeNextToken();
      _skipWs();
      if (!hadLineBreak &&
          _peek() == 0x21 /* TS non-null `!` in chain: `user!.name`, `ref.current!.focus()` */ &&
          _peek(1) != 0x3D) {
        _pos++;
      } else if (_startsWith('?.')) {
        _pos += 2;
        _skipWs();
        if (_peek() == 0x3C && _trySkipGenericCallTypeArgs()) {
          expr = ScCallExpr(callee: expr, args: _parseCallArgs(), optional: true);
        } else if (_peek() == 0x28 /* ?.( */) {
          expr = ScCallExpr(callee: expr, args: _parseCallArgs(), optional: true);
        } else if (_peek() == 0x5B /* ?.[ */) {
          _pos++;
          final prop = _parseSequenceExpr();
          _expectSym(']');
          expr = ScMemberExpr(object: expr, property: prop, computed: true, optional: true);
        } else {
          final isPriv = _peek() == 0x23 /* private `#field` */;
          if (isPriv) _pos++;
          final prop = _parseIdent();
          expr = ScMemberExpr(
            object: expr,
            property: ScLiteralExpr(isPriv ? '#$prop' : prop),
            optional: true,
          );
        }
      } else if (_peek() == 0x2E /* . */ && !_startsWith('...')) {
        _pos++;
        _skipWs();
        final isPriv = _peek() == 0x23 /* private `#field` */;
        if (isPriv) _pos++;
        final prop = _parseIdent();
        expr = ScMemberExpr(
          object: expr,
          property: ScLiteralExpr(isPriv ? '#$prop' : prop),
        );
      } else if (_peek() == 0x5B /* [ */) {
        _pos++;
        final prop = _parseSequenceExpr();
        _expectSym(']');
        expr = ScMemberExpr(object: expr, property: prop, computed: true);
      } else if (_peek() == 0x3C && _trySkipGenericCallTypeArgs()) {
        if (_peek() == 0x60) {
          expr = _desugarTaggedTemplate(expr, _parseTemplateLiteral());
        } else {
          expr = ScCallExpr(callee: expr, args: _parseCallArgs());
        }
      } else if (_peek() == 0x28 /* ( */) {
        expr = ScCallExpr(callee: expr, args: _parseCallArgs());
      } else if (_peek() == 0x60 /* tagged template literal tag`...` */) {
        expr = _desugarTaggedTemplate(expr, _parseTemplateLiteral());
      } else {
        _pos = beforeWs;
        break;
      }
    }
    return expr;
  }

  ScCallExpr _desugarTaggedTemplate(ScExpr tag, ScTemplateLiteralExpr tpl) {
    final quasis = <ScArrayEntry>[];
    final values = <ScCallArg>[];
    var pendingText = '';
    for (final part in tpl.parts) {
      if (part.expr != null) {
        quasis.add(ScArrayEntry(ScLiteralExpr(pendingText)));
        pendingText = '';
        values.add(ScCallArg(part.expr!));
      } else {
        pendingText += part.text ?? '';
      }
    }
    quasis.add(ScArrayEntry(ScLiteralExpr(pendingText)));
    return ScCallExpr(
      callee: tag,
      args: <ScCallArg>[ScCallArg(ScArrayExpr(quasis)), ...values],
    );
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

    // JSX Element/Fragment OR legacy TS `<Type>expr` assertion
    if (c == 0x3C /* < */) {
      return _parseJsxOrAngleTypeCast();
    }
    // Grouping `(expr)` or sequence `(a, b)`
    if (c == 0x28 /* ( */) {
      _pos++;
      final inner = _parseSequenceExpr();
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
    // Class expression `class extends Foo { ... }`
    if (_peekKeyword('class')) {
      return ScClassExpr(_parseClassDecl(allowAnonymous: true));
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

    // Private field brand check (`#field in obj`)
    if (c == 0x23 /* # */ && _pos + 1 < _len && _isIdentStart(_peek(1))) {
      _pos++;
      return ScLiteralExpr('#${_parseIdent()}');
    }

    if (_isIdentStart(c)) {
      return ScIdentExpr(_parseIdent());
    }

    _fail('无法解析的语法标记 "${_src[_pos]}"');
  }

  ScFuncExpr _parseFuncExpr({required bool isAsync}) {
    _matchKeyword('function');
    _skipWs();
    var isGenerator = false;
    if (_peek() == 0x2A /* generator `function*` */) {
      isGenerator = true;
      _pos++;
      _skipWs();
    }
    String? name;
    if (!_eof && _isIdentStart(_peek())) {
      name = _parseIdent();
    }
    _skipOptionalGenericParams();
    final params = _parseFuncParams();
    _skipTypeAnnotation();
    final body = _parseBlockStmt();
    return ScFuncExpr(
      name: name,
      params: params,
      body: body,
      isAsync: isAsync,
      isGenerator: isGenerator,
    );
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
      } else {
        var isAsyncMethod = false;
        var entryKind = 'value';
        var isGenerator = false;
        bool looksLikePropModifier(String kw) {
          if (!_peekKeyword(kw)) return false;
          final s = _pos;
          _matchKeyword(kw);
          _skipWs();
          final next = _peek();
          _pos = s;
          return next != 0x3A /* : */ &&
              next != 0x2C /* , */ &&
              next != 0x7D /* } */ &&
              next != 0x28 /* ( */ &&
              next != 0x3D /* = */ &&
              (_isIdentStart(next) ||
                  next == 0x5B /* [ */ ||
                  next == 0x27 ||
                  next == 0x22 ||
                  next == 0x2A ||
                  _isDigit(next));
        }

        if (looksLikePropModifier('async')) {
          _matchKeyword('async');
          isAsyncMethod = true;
          _skipWs();
        } else if (looksLikePropModifier('get')) {
          _matchKeyword('get');
          entryKind = 'get';
          _skipWs();
        } else if (looksLikePropModifier('set')) {
          _matchKeyword('set');
          entryKind = 'set';
          _skipWs();
        }
        if (_peek() == 0x2A /* generator method `*foo()` */) {
          _pos++;
          isGenerator = true;
          _skipWs();
        }

        if (_peek() == 0x5B /* computed `[key]: val` or `[key]() {}` */) {
          _pos++;
          final keyExpr = _parseSequenceExpr();
          _expectSym(']');
          _skipOptionalGenericParams();
          _skipWs();
          if (_peek() == 0x28) {
            final params = _parseFuncParams();
            _skipTypeAnnotation();
            final body = _parseBlockStmt();
            entries.add(
              ScObjectEntry(
                keyExpr: keyExpr,
                kind: entryKind,
                value: ScFuncExpr(
                  params: params,
                  body: body,
                  isAsync: isAsyncMethod && entryKind == 'value',
                  isGenerator: isGenerator && entryKind == 'value',
                ),
              ),
            );
          } else {
            _expectSym(':');
            final val = _parseAssignment();
            entries.add(ScObjectEntry(keyExpr: keyExpr, value: val));
          }
        } else {
          final key = _parsePropertyName();
          _skipOptionalGenericParams();
          _skipWs();
          if (_peek() == 0x28 /* shorthand/getter/setter/generator method `foo() {}` */) {
            final params = _parseFuncParams();
            _skipTypeAnnotation();
            final body = _parseBlockStmt();
            entries.add(
              ScObjectEntry(
                staticKey: key,
                kind: entryKind,
                value: ScFuncExpr(
                  name: key,
                  params: params,
                  body: body,
                  isAsync: isAsyncMethod && entryKind == 'value',
                  isGenerator: isGenerator && entryKind == 'value',
                ),
              ),
            );
          } else if (_matchSym(':')) {
            final val = _parseAssignment();
            entries.add(ScObjectEntry(staticKey: key, value: val));
          } else if (_matchSym('=') /* destructuring assignment default `{ a = 1 } = obj` */) {
            final defVal = _parseAssignment();
            entries.add(
              ScObjectEntry(
                staticKey: key,
                value: ScAssignExpr('=', ScIdentExpr(key), defVal),
              ),
            );
          } else {
            // Shorthand `{ count }` -> `{ count: count }`
            entries.add(ScObjectEntry(staticKey: key, value: ScIdentExpr(key)));
          }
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
    final startPos = _pos;
    _pos++;
    final sb = StringBuffer();
    while (!_eof) {
      final charPos = _pos;
      final c = _src.codeUnitAt(_pos++);
      if (c == quote) return sb.toString();
      if (c == 0x0A || c == 0x0D) {
        _fail('字符串字面量中不允许未转义的换行符', charPos);
      }
      if (c == 0x5C /* \ */ && !_eof) {
        sb.write(_readEscape());
      } else {
        sb.writeCharCode(c);
      }
    }
    _fail('字符串未正确闭合', startPos);
  }

  static bool _isHexDigits(String s) {
    if (s.isEmpty) return false;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      final isHex =
          (c >= 0x30 && c <= 0x39) || // 0-9
          (c >= 0x41 && c <= 0x46) || // A-F
          (c >= 0x61 && c <= 0x66); // a-f
      if (!isHex) return false;
    }
    return true;
  }

  String _readEscape() {
    final escapeStart = _pos - 1;
    final e = _src.codeUnitAt(_pos++);
    switch (e) {
      case 0x6E: // n
        return '\n';
      case 0x72: // r
        return '\r';
      case 0x74: // t
        return '\t';
      case 0x62: // b
        return '\b';
      case 0x66: // f
        return '\f';
      case 0x76: // v
        return '\v';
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
      case 0x30: // \0
        return '\x00';
      case 0x0A: // line continuation \\\n
        return '';
      case 0x0D: // line continuation \\\r\n
        if (!_eof && _peek() == 0x0A) _pos++;
        return '';
      case 0x78: // \xNN
        if (_pos + 2 <= _len) {
          final hex = _src.substring(_pos, _pos + 2);
          final code = int.tryParse(hex, radix: 16);
          if (code != null) {
            _pos += 2;
            return String.fromCharCode(code);
          }
        }
        return 'x';
      case 0x75: // u
        if (!_eof && _peek() == 0x7B) {
          _pos++;
          final start = _pos;
          while (!_eof && _peek() != 0x7D && _peek() != 0x0A && _peek() != 0x0D) {
            _pos++;
          }
          if (_eof || _peek() != 0x7D) {
            _fail('Unicode 码点转义序列未闭合', escapeStart);
          }
          final hex = _src.substring(start, _pos);
          _pos++; // consume '}'
          if (hex.isEmpty) {
            _fail('空的 Unicode 码点转义序列 "\\u{}"', escapeStart);
          }
          if (!_isHexDigits(hex)) {
            _fail('非法的 Unicode 码点转义序列 "\\u{$hex}"', escapeStart);
          }
          final trimmed = hex.replaceFirst(RegExp(r'^0+'), '');
          final int code;
          if (trimmed.isEmpty) {
            code = 0;
          } else if (trimmed.length > 6) {
            _fail('Unicode 码点超出有效范围 (0x0..0x10FFFF): "\\u{$hex}"', escapeStart);
          } else {
            code = int.parse(trimmed, radix: 16);
          }
          if (code < 0 || code > 0x10FFFF) {
            _fail('Unicode 码点超出有效范围 (0x0..0x10FFFF): "\\u{$hex}"', escapeStart);
          }
          return String.fromCharCode(code);
        }
        if (_pos + 4 > _len) {
          _fail('非法的 Unicode 转义序列，\\u 后需要 4 位十六进制数字', escapeStart);
        }
        final hex = _src.substring(_pos, _pos + 4);
        if (!_isHexDigits(hex)) {
          _fail('非法的 Unicode 转义序列 "\\u$hex"', escapeStart);
        }
        _pos += 4;
        return String.fromCharCode(int.parse(hex, radix: 16));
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
        final expr = _parseSequenceExpr();
        _expectSym('}');
        parts.add(ScTemplatePart(expr: expr));
        continue;
      }
      sb.writeCharCode(c);
      _pos++;
    }
    _fail('模板字符串未正确闭合');
  }

  static const _validRegexFlags = <int>{
    0x64, // d
    0x67, // g
    0x69, // i
    0x6D, // m
    0x73, // s
    0x75, // u
    0x76, // v
    0x79, // y
  };

  ScRegexLiteralExpr _parseRegexLiteral() {
    _skipWs();
    final regexStart = _pos;
    _expectSym('/');
    final sb = StringBuffer();
    var inClass = false;
    var closed = false;
    while (!_eof) {
      final charPos = _pos;
      final c = _src.codeUnitAt(_pos++);
      if (c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029) {
        _fail('正则表达式字面量中不允许未转义的行终结符', charPos);
      }
      if (c == 0x5C /* \ */) {
        if (_eof) {
          _fail('正则表达式字面量未闭合', regexStart);
        }
        final nextPos = _pos;
        final next = _src.codeUnitAt(_pos++);
        if (next == 0x0A || next == 0x0D || next == 0x2028 || next == 0x2029) {
          _fail('正则表达式字面量中不允许行终结符', nextPos);
        }
        sb.writeCharCode(c);
        sb.writeCharCode(next);
        continue;
      }
      if (c == 0x5B) inClass = true;
      if (c == 0x5D) inClass = false;
      if (c == 0x2F && !inClass) {
        closed = true;
        break;
      }
      sb.writeCharCode(c);
    }
    if (!closed) {
      _fail('正则表达式字面量未闭合', regexStart);
    }
    final flagStart = _pos;
    final seenFlags = <int>{};
    while (!_eof && _isIdentPart(_peek())) {
      final flagPos = _pos;
      final fc = _src.codeUnitAt(_pos++);
      if (!_validRegexFlags.contains(fc)) {
        _fail('正则表达式包含非法修饰符 "${String.fromCharCode(fc)}"', flagPos);
      }
      if (!seenFlags.add(fc)) {
        _fail('正则表达式包含重复修饰符 "${String.fromCharCode(fc)}"', flagPos);
      }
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
      if (!_eof && _peek() == 0x6E /* BigInt `0xffn` */) _pos++;
      return int.tryParse(raw, radix: 16) ?? 0;
    }
    if (_startsWith('0b') || _startsWith('0B')) {
      _pos += 2;
      while (!_eof && (_peek() == 0x30 || _peek() == 0x31 || _peek() == 0x5F)) {
        _pos++;
      }
      final raw = _src.substring(start + 2, _pos).replaceAll('_', '');
      if (!_eof && _peek() == 0x6E) _pos++;
      return int.tryParse(raw, radix: 2) ?? 0;
    }
    if (_startsWith('0o') || _startsWith('0O')) {
      _pos += 2;
      while (!_eof && ((_peek() >= 0x30 && _peek() <= 0x37) || _peek() == 0x5F)) {
        _pos++;
      }
      final raw = _src.substring(start + 2, _pos).replaceAll('_', '');
      if (!_eof && _peek() == 0x6E) _pos++;
      return int.tryParse(raw, radix: 8) ?? 0;
    }
    while (!_eof && (_isDigit(_peek()) || _peek() == 0x5F)) {
      _pos++;
    }
    var isFloat = false;
    if (_peek() == 0x2E && _peek(1) != 0x2E) {
      // Allow `.5` and `1.5` and trailing-dot `1.` (unless followed by an identifier like `(1).toFixed()`)
      if (_isDigit(_peek(1)) || !_isIdentStart(_peek(1))) {
        isFloat = true;
        _pos++;
        while (!_eof && (_isDigit(_peek()) || _peek() == 0x5F)) {
          _pos++;
        }
      }
    }
    if (_peek() == 0x65 || _peek() == 0x45) {
      isFloat = true;
      _pos++;
      if (_peek() == 0x2B || _peek() == 0x2D) _pos++;
      while (!_eof && (_isDigit(_peek()) || _peek() == 0x5F)) {
        _pos++;
      }
    }
    final clean = _src.substring(start, _pos).replaceAll('_', '');
    if (!_eof && _peek() == 0x6E /* BigInt `123n` */) _pos++;
    if (!isFloat) {
      final iv = int.tryParse(clean);
      if (iv != null) return iv;
    }
    return double.tryParse(clean) ?? 0;
  }

  // -------------------------------------------------------------------------
  // JSX / TSX Parsing
  // -------------------------------------------------------------------------

  ScExpr _parseJsxOrAngleTypeCast() {
    final saved = _pos;
    // Fast-path: legacy TS primitive angle-bracket cast `<any>x`, `<string>x`, `<number>x`
    _expectSym('<');
    if (_peek() != 0x3E && _isIdentStart(_peek())) {
      final wStart = _pos;
      final word = _parseIdent();
      _skipWs();
      if (_tsPrimitiveTypeNames.contains(word) && _peek() == 0x3E) {
        _pos++;
        return _enterDepth(_parseUnary);
      }
      _pos = wStart;
    }
    _pos = saved;
    try {
      return _parseJsxElement();
    } on _ScriptingRecursionLimitError {
      rethrow;
    } on ScriptingSyntaxError {
      // Fallback for non-JSX `.ts` files using `<MyType>expr` angle-bracket assertions,
      // ONLY if the leading `<...>` has no JSX attributes and is followed by a valid unary expr.
      final errPos = _pos;
      _pos = saved;
      _skipOptionalGenericParams();
      if (_pos > saved && !_src.substring(saved, _pos).contains('=') && !_src.substring(saved, _pos).endsWith('/>')) {
        final afterCast = _pos;
        try {
          return _enterDepth(_parseUnary);
        } on _ScriptingRecursionLimitError {
          rethrow;
        } catch (_) {
          _pos = afterCast;
        }
      }
      _pos = errPos;
      rethrow;
    }
  }

  ScJsxElementExpr _parseJsxElement() => _enterDepth(_parseJsxElementInner);

  ScJsxElementExpr _parseJsxElementInner() {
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
    // Support TS generic JSX components: `<Picker<string> ...>`, `<List<Item> ...>`
    _skipOptionalGenericParams();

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
      if (_peek() == 0x7B /* {...spread} or {/* comment */} */) {
        _pos++;
        _skipWs();
        if (_peek() == 0x7D) {
          _pos++;
          continue;
        }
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
          val = _parseSequenceExpr();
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
        children.add(_parseSequenceExpr());
        _expectSym('}');
        continue;
      }
      textBuf.writeCharCode(c);
      _pos++;
    }
    _fail('JSX 标签 <${openTag.isEmpty ? 'Fragment' : openTag}> 缺少闭合标签');
  }

  static String _cleanJsxText(String raw) {
    String unescape(String s) => s
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');

    if (!raw.contains('\n') && !raw.contains('\r')) {
      return unescape(raw);
    }
    final lines = raw.replaceAll('\r\n', '\n').split('\n');
    final out = <String>[];
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (i > 0) line = line.trimLeft();
      if (i < lines.length - 1) line = line.trimRight();
      if (line.isNotEmpty) out.add(line);
    }
    return unescape(out.join(' '));
  }
}
