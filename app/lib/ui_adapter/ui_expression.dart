/// Sandboxed, zero-eval expression & template evaluator for GrassBag UI Adapter
/// and Mini-App reactive bindings (`{{state.count}}`, `{{item.title}}`, `{{!state.done}}`).
class GbExpressionContext {
  const GbExpressionContext({
    this.state = const <String, dynamic>{},
    this.host = const <String, dynamic>{},
    this.item,
    this.index,
  });

  final Map<String, dynamic> state;
  final Map<String, dynamic> host;
  final Object? item;
  final int? index;

  GbExpressionContext withLoop({Object? item, int? index}) => GbExpressionContext(
        state: state,
        host: host,
        item: item,
        index: index,
      );

  static final RegExp _mustacheRe = RegExp(r'\{\{([^{}]+)\}\}');

  /// Resolves a dynamic value:
  /// - If [raw] is a single `{{expr}}` string, returns the raw typed result (`bool`/`num`/`List`/etc.).
  /// - If [raw] contains interpolated `{{expr}}` segments, returns the interpolated string.
  /// - Recursively resolves Maps and Lists when [deep] is true.
  Object? resolve(Object? raw, {bool deep = false}) {
    if (raw == null) return null;
    if (raw is String) {
      if (!raw.contains('{{')) return raw;
      final trimmed = raw.trim();
      final exact = _mustacheRe.firstMatch(trimmed);
      if (exact != null && exact.start == 0 && exact.end == trimmed.length) {
        return evaluate(exact.group(1)!.trim());
      }
      return raw.replaceAllMapped(_mustacheRe, (m) {
        final v = evaluate(m.group(1)!.trim());
        if (v == null) return '';
        if (v is double && v == v.roundToDouble()) return v.toInt().toString();
        return v.toString();
      });
    }
    if (deep && raw is List) {
      return [for (final e in raw) resolve(e, deep: true)];
    }
    if (deep && raw is Map) {
      return <String, dynamic>{
        for (final e in raw.entries) e.key.toString(): resolve(e.value, deep: true),
      };
    }
    return raw;
  }

  String resolveString(Object? raw, {String fallback = ''}) {
    final v = resolve(raw);
    if (v == null) return fallback;
    if (v is double && v == v.roundToDouble()) return v.toInt().toString();
    return v.toString();
  }

  bool resolveBool(Object? raw, {bool fallback = false}) {
    final v = resolve(raw);
    if (v == null) return fallback;
    return isTruthy(v);
  }

  double resolveDouble(Object? raw, {double fallback = 0.0}) {
    final v = resolve(raw);
    if (v is num && v.isFinite) return v.toDouble();
    final parsed = double.tryParse(v?.toString().trim() ?? '');
    return (parsed != null && parsed.isFinite) ? parsed : fallback;
  }

  int resolveInt(Object? raw, {int fallback = 0}) {
    final v = resolve(raw);
    if (v is int) return v;
    if (v is num && v.isFinite) return v.round();
    return int.tryParse(v?.toString().trim() ?? '') ?? fallback;
  }

  static bool isTruthy(Object? v) {
    if (v == null) return false;
    if (v is bool) return v;
    if (v is num) return v != 0 && !v.isNaN;
    if (v is String) {
      final s = v.trim().toLowerCase();
      return s.isNotEmpty && s != 'false' && s != '0' && s != 'null';
    }
    if (v is Iterable) return v.isNotEmpty;
    if (v is Map) return v.isNotEmpty;
    return true;
  }

  /// Evaluates a single sandboxed expression without any code execution / reflection.
  Object? evaluate(String rawExpr) {
    final expr = rawExpr.trim();
    if (expr.isEmpty) return null;

    // Ternary `cond ? a : b`
    final qIdx = _findTopLevelChar(expr, '?');
    if (qIdx > 0) {
      final cIdx = _findTopLevelChar(expr, ':', start: qIdx + 1);
      if (cIdx > qIdx) {
        final cond = evaluate(expr.substring(0, qIdx));
        return isTruthy(cond)
            ? evaluate(expr.substring(qIdx + 1, cIdx))
            : evaluate(expr.substring(cIdx + 1));
      }
    }

    // Logical OR `||`
    final orIdx = _findTopLevelOp(expr, '||');
    if (orIdx > 0) {
      final left = evaluate(expr.substring(0, orIdx));
      if (isTruthy(left)) return left;
      return evaluate(expr.substring(orIdx + 2));
    }

    // Logical AND `&&`
    final andIdx = _findTopLevelOp(expr, '&&');
    if (andIdx > 0) {
      final left = evaluate(expr.substring(0, andIdx));
      if (!isTruthy(left)) return false;
      return evaluate(expr.substring(andIdx + 2));
    }

    // Equality & ordering comparisons
    for (final op in const ['==', '!=', '>=', '<=', '>', '<']) {
      final idx = _findTopLevelOp(expr, op);
      if (idx > 0) {
        final l = evaluate(expr.substring(0, idx));
        final r = evaluate(expr.substring(idx + op.length));
        return _compare(l, r, op);
      }
    }

    // Addition / subtraction (top-level, skipping leading unary +/-)
    for (final op in const ['+', '-']) {
      final idx = _findTopLevelOp(expr, op, allowStartZero: false);
      if (idx > 0) {
        final l = evaluate(expr.substring(0, idx));
        final r = evaluate(expr.substring(idx + 1));
        if (op == '+') {
          if (l is num && r is num) return l + r;
          return '${l ?? ''}${r ?? ''}';
        }
        if (l is num && r is num) return l - r;
        return 0;
      }
    }

    // Multiplication / division
    for (final op in const ['*', '/']) {
      final idx = _findTopLevelOp(expr, op, allowStartZero: false);
      if (idx > 0) {
        final l = evaluate(expr.substring(0, idx));
        final r = evaluate(expr.substring(idx + 1));
        if (l is num && r is num) {
          if (op == '*') return l * r;
          return r == 0 ? 0 : l / r;
        }
        return 0;
      }
    }

    // Parenthesized expression
    if (expr.startsWith('(') && expr.endsWith(')')) {
      return evaluate(expr.substring(1, expr.length - 1));
    }

    // Unary negation
    if (expr.startsWith('!')) {
      return !isTruthy(evaluate(expr.substring(1)));
    }

    // Literals
    if (expr == 'true') return true;
    if (expr == 'false') return false;
    if (expr == 'null') return null;
    if ((expr.startsWith("'") && expr.endsWith("'") && expr.length >= 2) ||
        (expr.startsWith('"') && expr.endsWith('"') && expr.length >= 2)) {
      return expr.substring(1, expr.length - 1);
    }
    final asInt = int.tryParse(expr);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(expr);
    if (asDouble != null && asDouble.isFinite) return asDouble;

    // Property path lookup
    return _lookupPath(expr);
  }

  Object? _lookupPath(String path) {
    final parts = path.split('.');
    if (parts.isEmpty) return null;
    final root = parts.first.trim();
    Object? cur;
    int startIdx = 1;
    switch (root) {
      case 'state':
        cur = state;
      case 'host':
        cur = host;
      case 'item':
        cur = item;
      case 'index':
        cur = index;
      default:
        // Implicit state lookup shorthand (`{{count}}` == `{{state.count}}`)
        cur = state;
        startIdx = 0;
    }
    for (var i = startIdx; i < parts.length; i++) {
      final seg = parts[i].trim();
      if (seg.isEmpty || cur == null) return null;
      if (cur is Map) {
        if (seg == 'length' && !cur.containsKey('length')) {
          cur = cur.length;
        } else {
          cur = cur[seg];
        }
      } else if (cur is List) {
        if (seg == 'length') {
          cur = cur.length;
        } else if (seg == 'isEmpty') {
          cur = cur.isEmpty;
        } else if (seg == 'isNotEmpty') {
          cur = cur.isNotEmpty;
        } else {
          final idx = int.tryParse(seg);
          cur = (idx != null && idx >= 0 && idx < cur.length) ? cur[idx] : null;
        }
      } else if (cur is String) {
        if (seg == 'length') {
          cur = cur.length;
        } else if (seg == 'isEmpty') {
          cur = cur.trim().isEmpty;
        } else if (seg == 'isNotEmpty') {
          cur = cur.trim().isNotEmpty;
        } else {
          return null;
        }
      } else {
        return null;
      }
    }
    return cur;
  }

  static bool _compare(Object? l, Object? r, String op) {
    if (op == '==') {
      if (l is num && r is num) return (l - r).abs() < 1e-9;
      return l?.toString() == r?.toString();
    }
    if (op == '!=') {
      return !_compare(l, r, '==');
    }
    final ln = l is num ? l.toDouble() : double.tryParse(l?.toString() ?? '');
    final rn = r is num ? r.toDouble() : double.tryParse(r?.toString() ?? '');
    if (ln == null || rn == null) return false;
    return switch (op) {
      '>' => ln > rn,
      '>=' => ln >= rn,
      '<' => ln < rn,
      '<=' => ln <= rn,
      _ => false,
    };
  }

  static int _findTopLevelChar(String s, String ch, {int start = 0}) {
    var depth = 0;
    String? quote;
    for (var i = start; i < s.length; i++) {
      final c = s[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        quote = c;
      } else if (c == '(') {
        depth++;
      } else if (c == ')') {
        depth--;
      } else if (depth == 0 && c == ch) {
        return i;
      }
    }
    return -1;
  }

  static int _findTopLevelOp(String s, String op, {bool allowStartZero = true}) {
    var depth = 0;
    String? quote;
    for (var i = allowStartZero ? 0 : 1; i <= s.length - op.length; i++) {
      final c = s[i];
      if (quote != null) {
        if (c == quote) quote = null;
        continue;
      }
      if (c == "'" || c == '"') {
        quote = c;
        continue;
      }
      if (c == '(') {
        depth++;
        continue;
      }
      if (c == ')') {
        depth--;
        continue;
      }
      if (depth == 0 && s.startsWith(op, i)) {
        // Avoid matching single `>` / `<` inside `>=` / `<=` or `!=`
        if (op.length == 1 && i + 1 < s.length && s[i + 1] == '=') continue;
        if (op.length == 1 && i > 0 && (s[i - 1] == '>' || s[i - 1] == '<' || s[i - 1] == '!' || s[i - 1] == '=')) {
          continue;
        }
        return i;
      }
    }
    return -1;
  }
}
