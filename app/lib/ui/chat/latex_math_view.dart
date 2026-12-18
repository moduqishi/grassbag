import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

final Map<String, _MathNode> _latexAstLru = <String, _MathNode>{};
const int _kMaxLatexAstLru = 256;
const int _kMaxLatexInputLength = 8192;
const int _kMaxLatexFallbackTextLength = 512;
const int _kMaxParseRecursionDepth = 64;
const int _kMaxAstNodes = 1024;
const int _kMaxRenderDepth = 32;
const int _kMaxRenderRecursionDepth = 64;
const int _kMaxMatrixRows = 32;
const int _kMaxMatrixCols = 24;

void clearLatexAstCacheForTest() => _latexAstLru.clear();
int get latexAstCacheSizeForTest => _latexAstLru.length;

/// Pure-Flutter, zero-dependency 2D LaTeX mathematical typesetter for GrassBag.
///
/// Renders true 2D stacked fractions (`\frac`, `\dfrac`, `\tfrac`, `\binom`), custom-painted
/// radicals (`\sqrt[n]{...}`) with continuous vinculum overbars, simultaneous 2D superscripts &
/// subscripts (`x_i^2`), display-mode big-operator limits (`\sum_{i=1}^n`, `\int_a^b`, `\lim`),
/// stretchy custom-painted tall delimiters (`\left( ... \right]`), 2D matrices/cases/aligned
/// environments (`pmatrix`, `bmatrix`, `Bmatrix`, `vmatrix`, `cases`, `aligned`, `array`),
/// vector/bar/hat/brace accents, and full Greek/mathematical symbol sets at 120Hz.
class GrassBagLatexMath extends StatelessWidget {
  const GrassBagLatexMath({
    super.key,
    required this.latex,
    this.isDisplay = false,
    this.fontSize,
    this.color,
    this.highlightBackground,
    this.selectableCopyText,
    this.onCopied,
  });

  final String latex;
  final bool isDisplay;
  final double? fontSize;
  final Color? color;
  final Color? highlightBackground;
  final String? selectableCopyText;
  final VoidCallback? onCopied;

  static final RegExp _kCjkRe = RegExp(r'[\u4E00-\u9FFF]');

  /// Returns `true` when [rawLatex] is a single-line expression without 2D stacked fractions,
  /// matrices, radicals, tall `\left...\right` delimiters, or vertically stacked limits —
  /// allowing inline `WidgetSpan` to align directly to `TextBaseline.alphabetic`!
  static bool prefersBaselineAlignment(String rawLatex) {
    final ast = _parseCached(rawLatex);
    return !_containsTall2dNode(ast);
  }

  static bool _containsTall2dNode(_MathNode node, {int depth = 0}) {
    if (depth >= _kMaxRenderRecursionDepth) return false;
    final nextDepth = depth + 1;
    return switch (node) {
      _MathFraction() || _MathMatrix() || _MathSubstack() || _MathSqrt() || _MathDelimited() => true,
      _MathScripts(:final base, :final sup, :final sub, :final forceStackLimits) =>
        forceStackLimits == true ||
            (sup != null && _containsTall2dNode(sup, depth: nextDepth)) ||
            (sub != null && _containsTall2dNode(sub, depth: nextDepth)) ||
            _containsTall2dNode(base, depth: nextDepth),
      _MathAccent(:final base, :final kind) =>
        kind == 'overbrace' ||
            kind == 'underbrace' ||
            kind == 'boxed' ||
            _containsTall2dNode(base, depth: nextDepth),
      _MathColored(:final child) => _containsTall2dNode(child, depth: nextDepth),
      _MathRow(:final children) => children.any((c) => _containsTall2dNode(c, depth: nextDepth)),
      _ => false,
    };
  }

  static _MathNode _parseCached(String raw) {
    if (raw.length > _kMaxLatexInputLength) {
      final preview = raw.substring(0, math.min(raw.length, _kMaxLatexFallbackTextLength)).trim();
      return _MathToken(preview.isEmpty ? '…' : '$preview…');
    }
    final trimmed = raw.trim();
    final hit = _latexAstLru.remove(trimmed);
    if (hit != null) {
      _latexAstLru[trimmed] = hit;
      return hit;
    }
    final parsed = _LatexParser(trimmed).parseFull();
    _latexAstLru[trimmed] = parsed;
    while (_latexAstLru.length > _kMaxLatexAstLru) {
      _latexAstLru.remove(_latexAstLru.keys.first);
    }
    return parsed;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final baseSize = fontSize ?? (isDisplay ? 16.5 : 15.0);
    final fg = color ?? t.text;
    final ast = _parseCached(latex);
    final ctx = _MathRenderContext(
      tokens: t,
      fontSize: baseSize,
      color: fg,
      displayStyle: isDisplay,
      depth: 0,
    );

    Widget rendered = _buildNode(ast, ctx);
    if (highlightBackground != null) {
      rendered = DecoratedBox(
        decoration: BoxDecoration(
          color: highlightBackground,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 0.5),
          child: rendered,
        ),
      );
    }

    void copyRawLatex() {
      GrassBagHaptics.confirm();
      Clipboard.setData(ClipboardData(text: latex.trim()));
      onCopied?.call();
    }

    if (!isDisplay) {
      final copyAnchor = selectableCopyText;
      Widget inlineWidget = GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPress: copyRawLatex,
        child: rendered,
      );
      if (copyAnchor != null && copyAnchor.isNotEmpty) {
        inlineWidget = Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            SelectionContainer.disabled(child: inlineWidget),
            SizedBox(
              width: 0.1,
              height: 1.0,
              child: OverflowBox(
                maxWidth: 2.0,
                maxHeight: 2.0,
                child: Text(
                  copyAnchor,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.clip,
                  style: const TextStyle(
                    fontSize: 0.5,
                    height: 1.0,
                    color: Color(0x01808080),
                  ),
                ),
              ),
            ),
          ],
        );
      }
      return Semantics(
        label: latex,
        child: inlineWidget,
      );
    }

    return Semantics(
      label: latex,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPress: copyRawLatex,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: rendered,
          ),
        ),
      ),
    );
  }
}

@immutable
class _MathRenderContext {
  const _MathRenderContext({
    required this.tokens,
    required this.fontSize,
    required this.color,
    required this.displayStyle,
    required this.depth,
    this.recursionDepth = 0,
  });

  final GrassBagTokens tokens;
  final double fontSize;
  final Color color;
  final bool displayStyle;
  final int depth;
  final int recursionDepth;

  _MathRenderContext smaller({double factor = 0.74, bool? display}) => _MathRenderContext(
        tokens: tokens,
        fontSize: math.max(9.5, fontSize * factor),
        color: color,
        displayStyle: display ?? false,
        depth: depth + 1,
        recursionDepth: recursionDepth + 1,
      );

  _MathRenderContext withColor(Color nextColor) => _MathRenderContext(
        tokens: tokens,
        fontSize: fontSize,
        color: nextColor,
        displayStyle: displayStyle,
        depth: depth,
        recursionDepth: recursionDepth + 1,
      );

  _MathRenderContext descend() => _MathRenderContext(
        tokens: tokens,
        fontSize: fontSize,
        color: color,
        displayStyle: displayStyle,
        depth: depth,
        recursionDepth: recursionDepth + 1,
      );
}

enum _MathFontStyle { normal, italic, bold, boldItalic, monospace, uprightText }

sealed class _MathNode {
  const _MathNode();
}

class _MathRow extends _MathNode {
  const _MathRow(this.children);
  final List<_MathNode> children;
}

class _MathSpace extends _MathNode {
  const _MathSpace(this.em);
  final double em;
}

class _MathToken extends _MathNode {
  const _MathToken(
    this.text, {
    this.fontStyle = _MathFontStyle.normal,
    this.isBinaryOrRel = false,
    this.isBigOp = false,
    this.isIntegral = false,
  });

  final String text;
  final _MathFontStyle fontStyle;
  final bool isBinaryOrRel;
  final bool isBigOp;
  final bool isIntegral;
}

class _MathFraction extends _MathNode {
  const _MathFraction(
    this.numerator,
    this.denominator, {
    this.hasRule = true,
    this.leftDelim,
    this.rightDelim,
    this.forceDisplay = false,
  });

  final _MathNode numerator;
  final _MathNode denominator;
  final bool hasRule;
  final String? leftDelim;
  final String? rightDelim;
  final bool forceDisplay;
}

class _MathSqrt extends _MathNode {
  const _MathSqrt(this.radicand, {this.index});
  final _MathNode radicand;
  final _MathNode? index;
}

class _MathScripts extends _MathNode {
  const _MathScripts(
    this.base, {
    this.sup,
    this.sub,
    this.stackLimits = false,
    this.forceStackLimits,
  });

  final _MathNode base;
  final _MathNode? sup;
  final _MathNode? sub;
  final bool stackLimits;
  final bool? forceStackLimits;
}

class _MathDelimited extends _MathNode {
  const _MathDelimited(
    this.segments,
    this.left,
    this.right, {
    this.middleDelims = const <String>[],
  });
  final List<_MathNode> segments;
  final String left;
  final String right;
  final List<String> middleDelims;
}

class _MathAccent extends _MathNode {
  const _MathAccent(this.base, this.kind);
  final _MathNode base;
  final String kind;
}

class _MathSubstack extends _MathNode {
  const _MathSubstack(this.rows);
  final List<_MathNode> rows;
}

class _MathColored extends _MathNode {
  const _MathColored(this.child, this.colorSpec);
  final _MathNode child;
  final String colorSpec;
}

class _MathMatrix extends _MathNode {
  const _MathMatrix(
    this.rows, {
    this.leftDelim = '',
    this.rightDelim = '',
    this.isCases = false,
    this.isAligned = false,
  });

  final List<List<_MathNode>> rows;
  final String leftDelim;
  final String rightDelim;
  final bool isCases;
  final bool isAligned;
}

const Map<String, String> _kLatexSymbols = <String, String>{
  // Lowercase Greek
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ϵ',
  'varepsilon': 'ε',
  'zeta': 'ζ',
  'eta': 'η',
  'theta': 'θ',
  'vartheta': 'ϑ',
  'iota': 'ι',
  'kappa': 'κ',
  'lambda': 'λ',
  'mu': 'μ',
  'nu': 'ν',
  'xi': 'ξ',
  'pi': 'π',
  'varpi': 'ϖ',
  'rho': 'ρ',
  'varrho': 'ϱ',
  'sigma': 'σ',
  'varsigma': 'ς',
  'tau': 'τ',
  'upsilon': 'υ',
  'phi': 'ϕ',
  'varphi': 'φ',
  'chi': 'χ',
  'psi': 'ψ',
  'omega': 'ω',
  // Uppercase Greek
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Theta': 'Θ',
  'Lambda': 'Λ',
  'Xi': 'Ξ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Upsilon': 'Υ',
  'Phi': 'Φ',
  'Psi': 'Ψ',
  'Omega': 'Ω',
  // Relations & arrows
  'le': '≤',
  'leq': '≤',
  'leqslant': '⩽',
  'ge': '≥',
  'geq': '≥',
  'geqslant': '⩾',
  'neq': '≠',
  'ne': '≠',
  'approx': '≈',
  'sim': '∼',
  'simeq': '≃',
  'cong': '≅',
  'equiv': '≡',
  'propto': '∝',
  'll': '≪',
  'gg': '≫',
  'prec': '≺',
  'succ': '≻',
  'subset': '⊂',
  'supset': '⊃',
  'subseteq': '⊆',
  'supseteq': '⊇',
  'in': '∈',
  'notin': '∉',
  'ni': '∋',
  'mid': '∣',
  'parallel': '∥',
  'perp': '⊥',
  'vdash': '⊢',
  'models': '⊨',
  'to': '→',
  'rightarrow': '→',
  'leftarrow': '←',
  'leftrightarrow': '↔',
  'Rightarrow': '⇒',
  'Leftarrow': '⇐',
  'Leftrightarrow': '⇔',
  'iff': '⟺',
  'implies': '⟹',
  'mapsto': '↦',
  'longmapsto': '⟼',
  'longrightarrow': '⟶',
  'longleftarrow': '⟵',
  'uparrow': '↑',
  'downarrow': '↓',
  'nearrow': '↗',
  'searrow': '↘',
  // Binary ops & logic
  'times': '×',
  'div': '÷',
  'cdot': '·',
  'pm': '±',
  'mp': '∓',
  'ast': '∗',
  'star': '⋆',
  'circ': '∘',
  'bullet': '∙',
  'oplus': '⊕',
  'ominus': '⊖',
  'otimes': '⊗',
  'odot': '⊙',
  'cup': '∪',
  'cap': '∩',
  'setminus': '∖',
  'vee': '∨',
  'lor': '∨',
  'wedge': '∧',
  'land': '∧',
  'neg': '¬',
  'lnot': '¬',
  'forall': '∀',
  'exists': '∃',
  'nexists': '∄',
  'emptyset': '∅',
  'varnothing': '∅',
  'infty': '∞',
  'partial': '∂',
  'nabla': '∇',
  'hbar': 'ℏ',
  'ell': 'ℓ',
  'Re': 'ℜ',
  'Im': 'ℑ',
  'wp': '℘',
  'aleph': 'ℵ',
  'angle': '∠',
  'triangle': '△',
  'square': '□',
  'checkmark': '✓',
  'dagger': '†',
  'ddagger': '‡',
  'dots': '…',
  'ldots': '…',
  'cdots': '⋯',
  'vdots': '⋮',
  'ddots': '⋱',
  'prime': '′',
  'degree': '°',
  // Delimiters
  'langle': '⟨',
  'rangle': '⟩',
  'lceil': '⌈',
  'rceil': '⌉',
  'lfloor': '⌊',
  'rfloor': '⌋',
  'vert': '|',
  'Vert': '‖',
};

const Set<String> _kRelationOrBinarySymbols = <String>{
  '=',
  '+',
  '−',
  '-',
  '×',
  '÷',
  '·',
  '±',
  '∓',
  '≤',
  '⩽',
  '≥',
  '⩾',
  '≠',
  '≈',
  '∼',
  '≃',
  '≅',
  '≡',
  '∝',
  '⊂',
  '⊃',
  '⊆',
  '⊇',
  '∈',
  '∉',
  '∪',
  '∩',
  '⊕',
  '⊗',
  '→',
  '←',
  '↔',
  '⇒',
  '⇐',
  '⇔',
  '⟺',
  '⟹',
  '↦',
};

const Map<String, String> _kBigOperators = <String, String>{
  'sum': '∑',
  'prod': '∏',
  'coprod': '∐',
  'bigcup': '⋃',
  'bigcap': '⋂',
  'bigoplus': '⨁',
  'bigotimes': '⨂',
  'bigsqcup': '⨆',
  'bigvee': '⋁',
  'bigwedge': '⋀',
};

const Map<String, String> _kIntegrals = <String, String>{
  'int': '∫',
  'iint': '∬',
  'iiint': '∭',
  'oint': '∮',
};

const Set<String> _kLimitWordOperators = <String>{
  'lim',
  'limsup',
  'liminf',
  'max',
  'min',
  'sup',
  'inf',
  'argmax',
  'argmin',
  'det',
  'gcd',
};

const Set<String> _kUprightFunctions = <String>{
  'sin',
  'cos',
  'tan',
  'cot',
  'sec',
  'csc',
  'arcsin',
  'arccos',
  'arctan',
  'sinh',
  'cosh',
  'tanh',
  'coth',
  'ln',
  'log',
  'lg',
  'exp',
  'deg',
  'dim',
  'ker',
  'hom',
  'arg',
  'Pr',
  'rank',
  'tr',
  'diag',
  'mod',
  'bmod',
};

const Map<String, String> _kBlackboardBold = <String, String>{
  'A': '𝔸',
  'B': '𝔹',
  'C': 'ℂ',
  'D': '𝔻',
  'E': '𝔼',
  'F': '𝔽',
  'G': '𝔾',
  'H': 'ℍ',
  'I': '𝕀',
  'J': '𝕁',
  'K': '𝕂',
  'L': '𝕃',
  'M': '𝕄',
  'N': 'ℕ',
  'O': '𝕆',
  'P': 'ℙ',
  'Q': 'ℚ',
  'R': 'ℝ',
  'S': '𝕊',
  'T': '𝕋',
  'U': '𝕌',
  'V': '𝕍',
  'W': '𝕎',
  'X': '𝕏',
  'Y': '𝕐',
  'Z': 'ℤ',
  '1': '𝟙',
};

class _ParseBudget {
  int count = 0;

  bool get exhausted => count >= _kMaxAstNodes;

  bool tryConsume() {
    if (count >= _kMaxAstNodes) return false;
    count++;
    return true;
  }
}

class _LatexParser {
  _LatexParser(
    this.src, {
    int initialDepth = 0,
    _ParseBudget? budget,
  })  : _parseDepth = initialDepth,
        _budget = budget ?? _ParseBudget();

  static const int _maxParseRecursionDepth = _kMaxParseRecursionDepth;

  final String src;
  int pos = 0;
  int _parseDepth;
  final _ParseBudget _budget;

  bool get eof => pos >= src.length;

  String peek([int offset = 0]) {
    final idx = pos + offset;
    return (idx >= 0 && idx < src.length) ? src[idx] : '';
  }

  void skipSpaces() {
    while (!eof) {
      final cu = src.codeUnitAt(pos);
      if (cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D) {
        pos++;
      } else {
        break;
      }
    }
  }

  void _skipOneAtom() {
    skipSpaces();
    if (eof) return;
    final ch = peek();
    if (ch == '{') {
      _parseRawBracedString();
      return;
    }
    if (ch == '[') {
      _skipBracketGroup();
      return;
    }
    if (ch == '\\') {
      pos++;
      if (eof) return;
      if (_isLetter(peek())) {
        while (!eof && _isLetter(peek())) {
          pos++;
        }
      } else {
        pos++;
      }
      return;
    }
    pos++;
  }

  void _skipBracketGroup() {
    if (eof || peek() != '[') return;
    pos++; // '['
    _skipToBracketEnd();
    if (!eof && peek() == ']') pos++;
  }

  void _skipToBracketEnd() {
    var bracketDepth = 0;
    var braceDepth = 0;
    while (!eof) {
      final ch = peek();
      if (ch == '\\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (ch == '{') {
        braceDepth++;
      } else if (ch == '}' && braceDepth > 0) {
        braceDepth--;
      } else if (braceDepth == 0) {
        if (ch == '[') {
          bracketDepth++;
        } else if (ch == ']') {
          if (bracketDepth == 0) return;
          bracketDepth--;
        }
      }
      pos++;
    }
  }

  void _skipToSequenceEnd({
    required bool stopOnBrace,
    bool stopOnRight = false,
    bool stopOnMiddle = false,
    bool stopOnMatrixSep = false,
    bool stopOnEndEnv = false,
  }) {
    var braceDepth = 0;
    while (!eof) {
      final c = peek();
      if (braceDepth == 0) {
        if (stopOnBrace && c == '}') break;
        if (stopOnMatrixSep && (c == '&' || (c == '\\' && peek(1) == '\\'))) break;
        if (stopOnEndEnv && src.startsWith(r'\end', pos) && !_isLetter(peek(4))) break;
        if (stopOnRight && src.startsWith(r'\right', pos) && !_isLetter(peek(6))) break;
        if (stopOnMiddle && src.startsWith(r'\middle', pos) && !_isLetter(peek(7))) break;
      }
      if (c == '\\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (c == '{') {
        braceDepth++;
      } else if (c == '}' && braceDepth > 0) {
        braceDepth--;
      }
      pos++;
    }
  }

  /// Skips remaining tokens in an environment at nesting level 0 until:
  /// - [stopOnRowEnd] == true: right before `\\` or `\end{envName}` (or EOF)
  /// - [stopOnRowEnd] == false: consumes `\end{envName}` (or reaches EOF)
  void _skipMatrixRest(String envName, {required bool stopOnRowEnd}) {
    final endTag = '\\end{$envName}';
    var envDepth = 0;
    var braceDepth = 0;
    while (!eof) {
      if (envDepth == 0 && braceDepth == 0) {
        if (src.startsWith(endTag, pos)) {
          if (!stopOnRowEnd) {
            pos += endTag.length;
          }
          return;
        }
        if (stopOnRowEnd && peek() == '\\' && peek(1) == '\\') {
          return;
        }
      }
      final ch = peek();
      if (ch == '\\') {
        if (src.startsWith(r'\begin', pos) && !_isLetter(peek(6))) {
          pos += 6;
          _parseRawBracedString();
          envDepth++;
          continue;
        }
        if (src.startsWith(r'\end', pos) && !_isLetter(peek(4))) {
          if (envDepth == 0) {
            if (!stopOnRowEnd) {
              pos += 4;
              _parseRawBracedString();
            }
            return;
          }
          pos += 4;
          _parseRawBracedString();
          envDepth--;
          continue;
        }
        pos += (pos + 1 < src.length) ? 2 : 1;
        continue;
      }
      if (ch == '{') {
        braceDepth++;
      } else if (ch == '}' && braceDepth > 0) {
        braceDepth--;
      }
      pos++;
    }
  }

  _MathNode parseFull() => _collapse(_parseSequence(stopOnBrace: false));

  _MathNode _collapse(List<_MathNode> nodes) {
    if (nodes.isEmpty) return const _MathToken('');
    if (nodes.length == 1) return nodes.first;
    return _MathRow(nodes);
  }

  List<_MathNode> _parseSequence({
    required bool stopOnBrace,
    bool stopOnRight = false,
    bool stopOnMiddle = false,
    bool stopOnMatrixSep = false,
    bool stopOnEndEnv = false,
  }) {
    if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
      _budget.tryConsume();
      _skipToSequenceEnd(
        stopOnBrace: stopOnBrace,
        stopOnRight: stopOnRight,
        stopOnMiddle: stopOnMiddle,
        stopOnMatrixSep: stopOnMatrixSep,
        stopOnEndEnv: stopOnEndEnv,
      );
      return const <_MathNode>[_MathToken('…')];
    }
    _parseDepth++;
    try {
      final items = <_MathNode>[];
      while (!eof) {
        skipSpaces();
        if (eof) break;
        if (_budget.exhausted) {
          _skipToSequenceEnd(
            stopOnBrace: stopOnBrace,
            stopOnRight: stopOnRight,
            stopOnMiddle: stopOnMiddle,
            stopOnMatrixSep: stopOnMatrixSep,
            stopOnEndEnv: stopOnEndEnv,
          );
          items.add(const _MathToken('…'));
          break;
        }
        final ch = peek();
        if (stopOnBrace && ch == '}') {
          break;
        }
        if (stopOnMatrixSep && (ch == '&' || (ch == '\\' && peek(1) == '\\'))) {
          break;
        }
        if (stopOnEndEnv && src.startsWith(r'\end', pos) && !_isLetter(peek(4))) {
          break;
        }
        if (stopOnRight && src.startsWith(r'\right', pos) && !_isLetter(peek(6))) {
          break;
        }
        if (stopOnMiddle && src.startsWith(r'\middle', pos) && !_isLetter(peek(7))) {
          break;
        }
        if (src.startsWith(r'\color', pos) && !_isLetter(peek(6))) {
          _budget.tryConsume();
          pos += 6;
          final colorSpec = _parseRawBracedString().trim();
          final rest = _collapse(
            _parseSequence(
              stopOnBrace: stopOnBrace,
              stopOnRight: stopOnRight,
              stopOnMiddle: stopOnMiddle,
              stopOnMatrixSep: stopOnMatrixSep,
              stopOnEndEnv: stopOnEndEnv,
            ),
          );
          if (colorSpec.isNotEmpty) {
            items.add(_MathColored(rest, colorSpec));
          } else {
            items.add(rest);
          }
          break;
        }
        if (src.startsWith(r'\over', pos) && !_isLetter(peek(5))) {
          _budget.tryConsume();
          pos += 5;
          final numNode = _collapse(List<_MathNode>.of(items));
          items.clear();
          final denNode = _collapse(
            _parseSequence(
              stopOnBrace: stopOnBrace,
              stopOnRight: stopOnRight,
              stopOnMiddle: stopOnMiddle,
              stopOnMatrixSep: stopOnMatrixSep,
              stopOnEndEnv: stopOnEndEnv,
            ),
          );
          items.add(_MathFraction(numNode, denNode));
          break;
        }
        if (src.startsWith(r'\choose', pos) && !_isLetter(peek(7))) {
          _budget.tryConsume();
          pos += 7;
          final numNode = _collapse(List<_MathNode>.of(items));
          items.clear();
          final denNode = _collapse(
            _parseSequence(
              stopOnBrace: stopOnBrace,
              stopOnRight: stopOnRight,
              stopOnMiddle: stopOnMiddle,
              stopOnMatrixSep: stopOnMatrixSep,
              stopOnEndEnv: stopOnEndEnv,
            ),
          );
          items.add(
            _MathFraction(
              numNode,
              denNode,
              hasRule: false,
              leftDelim: '(',
              rightDelim: ')',
            ),
          );
          break;
        }

        final prevPos = pos;
        final atom = _parseAtomWithScripts();
        if (atom != null) {
          items.add(atom);
        } else {
          break;
        }
        if (pos == prevPos) {
          pos++;
        }
      }
      return items;
    } finally {
      _parseDepth--;
    }
  }

  _MathNode? _parseAtomWithScripts() {
    var base = _parsePrimaryAtom();
    if (base == null) return null;

    List<_MathNode>? supItems;
    List<_MathNode>? subItems;
    var primes = '';
    bool? explicitLimits;

    while (!eof) {
      skipSpaces();
      if (_budget.exhausted) break;
      if (src.startsWith(r'\limits', pos) && !_isLetter(peek(7))) {
        pos += 7;
        explicitLimits = true;
        continue;
      }
      if (src.startsWith(r'\nolimits', pos) && !_isLetter(peek(9))) {
        pos += 9;
        explicitLimits = false;
        continue;
      }
      final ch = peek();
      if (ch == "'") {
        pos++;
        primes += '′';
        continue;
      }
      if (ch == '^') {
        pos++;
        final nextSup = _parseScriptArg();
        (supItems ??= <_MathNode>[]).add(nextSup);
        continue;
      }
      if (ch == '_') {
        pos++;
        final nextSub = _parseScriptArg();
        (subItems ??= <_MathNode>[]).add(nextSub);
        continue;
      }
      break;
    }

    if (primes.isNotEmpty) {
      final primeTok = _MathToken(primes);
      if (supItems == null) {
        supItems = <_MathNode>[primeTok];
      } else {
        supItems.insert(0, primeTok);
      }
    }

    final sup = supItems == null ? null : _collapse(supItems);
    final sub = subItems == null ? null : _collapse(subItems);

    if (sup == null && sub == null) return base;
    final isBraceLimit =
        base is _MathAccent && (base.kind == 'overbrace' || base.kind == 'underbrace');
    final stackLimits = (base is _MathToken && base.isBigOp) || isBraceLimit;
    return _MathScripts(
      base,
      sup: sup,
      sub: sub,
      stackLimits: stackLimits,
      forceStackLimits: explicitLimits ?? (isBraceLimit ? true : null),
    );
  }

  _MathNode _parseScriptArg() {
    skipSpaces();
    if (eof) return const _MathToken('');
    if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
      _budget.tryConsume();
      _skipOneAtom();
      return const _MathToken('…');
    }
    if (peek() == '{') {
      return _parseBracedGroup();
    }
    return _parsePrimaryAtom() ?? const _MathToken('');
  }

  _MathNode _parseBracedGroup() {
    skipSpaces();
    if (eof) return const _MathToken('');
    if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
      _budget.tryConsume();
      _skipOneAtom();
      return const _MathToken('…');
    }
    if (peek() != '{') {
      return _parsePrimaryAtom() ?? const _MathToken('');
    }
    pos++; // consume '{'
    final seq = _parseSequence(stopOnBrace: true);
    if (!eof && peek() == '}') pos++;
    return _collapse(seq);
  }

  String _parseRawBracedString() {
    skipSpaces();
    if (eof) return '';
    if (peek() != '{') {
      final ch = peek();
      pos++;
      return ch;
    }
    pos++; // '{'
    final start = pos;
    var depth = 1;
    while (!eof && depth > 0) {
      final c = src[pos];
      if (c == '\\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
        if (depth == 0) {
          final out = src.substring(start, pos);
          pos++;
          return out;
        }
      }
      pos++;
    }
    return src.substring(start, pos);
  }

  _MathNode? _parseOptionalBracketGroup() {
    skipSpaces();
    if (eof || peek() != '[') return null;
    if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
      _budget.tryConsume();
      _skipBracketGroup();
      return const _MathToken('…');
    }
    _parseDepth++;
    try {
      pos++; // '['
      final items = <_MathNode>[];
      while (!eof && peek() != ']') {
        if (_budget.exhausted) {
          _skipToBracketEnd();
          items.add(const _MathToken('…'));
          break;
        }
        final prevPos = pos;
        final atom = _parseAtomWithScripts();
        if (atom == null) break;
        items.add(atom);
        if (pos == prevPos) pos++;
        skipSpaces();
      }
      if (!eof && peek() == ']') pos++;
      return _collapse(items);
    } finally {
      _parseDepth--;
    }
  }

  static bool _isLetter(String c) {
    if (c.isEmpty) return false;
    final cu = c.codeUnitAt(0);
    return (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
  }

  static bool _isDigit(String c) {
    if (c.isEmpty) return false;
    final cu = c.codeUnitAt(0);
    return cu >= 0x30 && cu <= 0x39;
  }

  _MathNode? _parsePrimaryAtom() {
    skipSpaces();
    if (eof) return null;
    if (_parseDepth >= _maxParseRecursionDepth || !_budget.tryConsume()) {
      _skipOneAtom();
      return const _MathToken('…');
    }
    _parseDepth++;
    try {
      final ch = peek();
      if (ch == '}') {
        pos++;
        return const _MathToken('');
      }
      if (ch == '{') {
        return _parseBracedGroup();
      }
      if (ch == '~') {
        pos++;
        return const _MathSpace(0.32);
      }
      if (ch == '&') {
        pos++;
        return const _MathSpace(0.5);
      }
      if (ch == '\\') {
        return _parseCommand();
      }

      // Group contiguous digits/decimals into a single upright number token
      if (_isDigit(ch)) {
        final start = pos;
        while (!eof && (_isDigit(peek()) || (peek() == '.' && _isDigit(peek(1))))) {
          pos++;
        }
        return _MathToken(src.substring(start, pos));
      }

      pos++;
      if (_isLetter(ch)) {
        return _MathToken(ch, fontStyle: _MathFontStyle.italic);
      }
      if (ch == '-') {
        return const _MathToken('−', isBinaryOrRel: true);
      }
      return _MathToken(
        ch,
        isBinaryOrRel: _kRelationOrBinarySymbols.contains(ch),
      );
    } finally {
      _parseDepth--;
    }
  }

  _MathNode _parseCommand() {
    if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
      _budget.tryConsume();
      _skipOneAtom();
      return const _MathToken('…');
    }
    _parseDepth++;
    try {
      return _parseCommandBody();
    } finally {
      _parseDepth--;
    }
  }

  _MathNode _parseCommandBody() {
    pos++; // skip '\'
    if (eof) return const _MathToken('');
    final first = peek();

    // Single non-letter escaped symbols: \{, \}, \%, \_, \$, \, \; \: \! \| \\
    if (!_isLetter(first)) {
      pos++;
      switch (first) {
        case ',':
          return const _MathSpace(0.18);
        case ':':
        case '>':
          return const _MathSpace(0.24);
        case ';':
          return const _MathSpace(0.32);
        case '!':
          return const _MathSpace(0.0);
        case ' ':
          return const _MathSpace(0.32);
        case '|':
          return const _MathToken('‖');
        case '{':
        case '}':
        case '%':
        case '\$':
        case '_':
        case '#':
        case '&':
          return _MathToken(first);
        case '\\':
          return const _MathSpace(0.5);
        default:
          return _MathToken(first);
      }
    }

    final start = pos;
    while (!eof && _isLetter(peek())) {
      pos++;
    }
    final cmd = src.substring(start, pos);

    // Spacing commands
    if (cmd == 'quad') return const _MathSpace(1.0);
    if (cmd == 'qquad') return const _MathSpace(1.8);
    if (cmd == 'enspace' || cmd == 'thinspace') return const _MathSpace(0.35);
    if (cmd == 'displaystyle' ||
        cmd == 'textstyle' ||
        cmd == 'scriptstyle' ||
        cmd == 'limits' ||
        cmd == 'nolimits' ||
        cmd == 'nonumber' ||
        cmd == 'notag') {
      return const _MathSpace(0.0);
    }

    // Environments: \begin{pmatrix} ... \end{pmatrix}
    if (cmd == 'begin') {
      final envName = _parseRawBracedString().trim();
      return _parseEnvironment(envName);
    }

    // Fractions & Binomials
    if (cmd == 'frac' || cmd == 'dfrac' || cmd == 'tfrac' || cmd == 'cfrac') {
      final numNode = _parseBracedGroup();
      final denNode = _parseBracedGroup();
      return _MathFraction(
        numNode,
        denNode,
        forceDisplay: cmd == 'dfrac' || cmd == 'cfrac',
      );
    }
    if (cmd == 'binom' || cmd == 'dbinom' || cmd == 'tbinom') {
      final top = _parseBracedGroup();
      final bot = _parseBracedGroup();
      return _MathFraction(
        top,
        bot,
        hasRule: false,
        leftDelim: '(',
        rightDelim: ')',
        forceDisplay: cmd == 'dbinom',
      );
    }

    // Roots: \sqrt[n]{x}
    if (cmd == 'sqrt') {
      final idx = _parseOptionalBracketGroup();
      final body = _parseBracedGroup();
      return _MathSqrt(body, index: idx);
    }

    // Stretchy delimiters: \left( ... \middle| ... \right)
    if (cmd == 'left') {
      final leftDelim = _parseDelimiterToken();
      final segments = <_MathNode>[];
      final middles = <String>[];
      while (!eof) {
        if (_budget.exhausted) {
          segments.add(const _MathToken('…'));
          break;
        }
        final seg = _parseSequence(stopOnBrace: false, stopOnRight: true, stopOnMiddle: true);
        segments.add(_collapse(seg));
        skipSpaces();
        if (src.startsWith(r'\middle', pos) && !_isLetter(peek(7))) {
          pos += 7;
          middles.add(_parseDelimiterToken());
          continue;
        }
        break;
      }
      var rightDelim = '.';
      skipSpaces();
      if (src.startsWith(r'\right', pos) && !_isLetter(peek(6))) {
        pos += 6;
        rightDelim = _parseDelimiterToken();
      }
      return _MathDelimited(segments, leftDelim, rightDelim, middleDelims: middles);
    }

    // Manual sizing modifiers: \bigl, \bigr, \Big, \bigg, \Bigg -> consume next delimiter cleanly
    if (cmd == 'big' ||
        cmd == 'bigl' ||
        cmd == 'bigr' ||
        cmd == 'Big' ||
        cmd == 'Bigl' ||
        cmd == 'Bigr' ||
        cmd == 'bigg' ||
        cmd == 'biggl' ||
        cmd == 'biggr' ||
        cmd == 'Bigg' ||
        cmd == 'Biggl' ||
        cmd == 'Biggr') {
      final d = _parseDelimiterToken();
      return _MathToken(d == '.' ? '' : d);
    }

    // Vertical relational/operator stacking & multi-line script substack
    if (cmd == 'overset' || cmd == 'stackrel') {
      final top = _parseBracedGroup();
      final base = _parseBracedGroup();
      return _MathScripts(base, sup: top, stackLimits: true, forceStackLimits: true);
    }
    if (cmd == 'underset') {
      final bot = _parseBracedGroup();
      final base = _parseBracedGroup();
      return _MathScripts(base, sub: bot, stackLimits: true, forceStackLimits: true);
    }
    if (cmd == 'substack') {
      return _parseSubstackGroup();
    }

    // Accents & over/under bars
    if (const {
      'hat',
      'widehat',
      'bar',
      'overline',
      'underline',
      'vec',
      'overrightarrow',
      'tilde',
      'widetilde',
      'dot',
      'ddot',
      'overbrace',
      'underbrace',
      'cancel',
      'bcancel',
      'xcancel',
      'sout',
    }.contains(cmd)) {
      final arg = _parseBracedGroup();
      return _MathAccent(arg, cmd);
    }

    // Text & font styling commands
    if (cmd == 'text' ||
        cmd == 'textrm' ||
        cmd == 'textbf' ||
        cmd == 'textit' ||
        cmd == 'mathrm' ||
        cmd == 'operatorname') {
      // Check for \operatorname*
      if (cmd == 'operatorname' && !eof && peek() == '*') {
        pos++;
        final raw = _unescapeLatexText(_parseRawBracedString());
        return _MathToken(raw, fontStyle: _MathFontStyle.uprightText, isBigOp: true);
      }
      final raw = _unescapeLatexText(_parseRawBracedString());
      return _MathToken(
        raw,
        fontStyle: cmd == 'textbf'
            ? _MathFontStyle.bold
            : (cmd == 'textit' ? _MathFontStyle.italic : _MathFontStyle.uprightText),
      );
    }
    if (cmd == 'texttt' || cmd == 'mathtt') {
      return _MathToken(_unescapeLatexText(_parseRawBracedString()), fontStyle: _MathFontStyle.monospace);
    }
    if (cmd == 'mathbf' || cmd == 'bm' || cmd == 'boldsymbol') {
      final raw = _parseRawBracedString();
      if (!raw.contains('\\') && !raw.contains('{')) {
        return _MathToken(raw, fontStyle: _MathFontStyle.bold);
      }
      if (_parseDepth >= _maxParseRecursionDepth || _budget.exhausted) {
        _budget.tryConsume();
        return const _MathToken('…', fontStyle: _MathFontStyle.bold);
      }
      return _applyFontStyle(
        _LatexParser(raw, initialDepth: _parseDepth, budget: _budget).parseFull(),
        _MathFontStyle.bold,
      );
    }
    if (cmd == 'mathit') {
      return _applyFontStyle(_parseBracedGroup(), _MathFontStyle.italic);
    }
    if (cmd == 'mathbb') {
      final raw = _parseRawBracedString().trim();
      final mapped = raw.split('').map((c) => _kBlackboardBold[c] ?? c).join();
      return _MathToken(mapped, fontStyle: _MathFontStyle.bold);
    }
    if (cmd == 'mathcal' || cmd == 'mathscr') {
      final raw = _parseRawBracedString().trim();
      return _MathToken(raw, fontStyle: _MathFontStyle.boldItalic);
    }
    if (cmd == 'boxed') {
      return _MathAccent(_parseBracedGroup(), 'boxed');
    }
    if (cmd == 'color' || cmd == 'textcolor') {
      final colorSpec = _parseRawBracedString().trim();
      if (cmd == 'textcolor') {
        final body = _parseBracedGroup();
        return colorSpec.isEmpty ? body : _MathColored(body, colorSpec);
      }
      return const _MathSpace(0.0);
    }
    if (cmd == 'tag') {
      final tagText = _parseRawBracedString();
      return _MathToken('  ($tagText)', fontStyle: _MathFontStyle.uprightText);
    }

    // Big operators, Integrals, Limit words & Upright trig/log functions
    if (_kBigOperators.containsKey(cmd)) {
      return _MathToken(_kBigOperators[cmd]!, isBigOp: true);
    }
    if (_kIntegrals.containsKey(cmd)) {
      return _MathToken(_kIntegrals[cmd]!, isIntegral: true);
    }
    if (_kLimitWordOperators.contains(cmd)) {
      final label = cmd == 'argmax'
          ? 'arg max'
          : (cmd == 'argmin' ? 'arg min' : (cmd == 'limsup' ? 'lim sup' : (cmd == 'liminf' ? 'lim inf' : cmd)));
      return _MathToken(label, fontStyle: _MathFontStyle.uprightText, isBigOp: true);
    }
    if (_kUprightFunctions.contains(cmd)) {
      return _MathToken(cmd, fontStyle: _MathFontStyle.uprightText);
    }

    // Symbol table lookup
    final sym = _kLatexSymbols[cmd];
    if (sym != null) {
      return _MathToken(
        sym,
        isBinaryOrRel: _kRelationOrBinarySymbols.contains(sym),
      );
    }

    // Graceful fallback: render unknown command name upright without crashing
    return _MathToken(cmd, fontStyle: _MathFontStyle.uprightText);
  }

  static String _unescapeLatexText(String raw) {
    if (!raw.contains('\\') && !raw.contains('~')) return raw;
    return raw
        .replaceAll(r'\%', '%')
        .replaceAll(r'\_', '_')
        .replaceAll(r'\&', '&')
        .replaceAll(r'\#', '#')
        .replaceAll(r'\$', r'$')
        .replaceAll(r'\{', '{')
        .replaceAll(r'\}', '}')
        .replaceAll('~', ' ');
  }

  _MathNode _parseSubstackGroup() {
    skipSpaces();
    if (eof || peek() != '{') {
      final single = _parsePrimaryAtom();
      return single == null ? const _MathToken('') : _MathSubstack([single]);
    }
    pos++; // '{'
    final rows = <_MathNode>[];
    while (!eof) {
      if (_budget.exhausted) {
        _skipToSequenceEnd(stopOnBrace: true);
        if (!eof && peek() == '}') pos++;
        rows.add(const _MathToken('…'));
        break;
      }
      final prevPos = pos;
      final seg = _parseSequence(stopOnBrace: true, stopOnMatrixSep: true);
      if (seg.isNotEmpty) rows.add(_collapse(seg));
      skipSpaces();
      if (eof) break;
      if (peek() == '}') {
        pos++;
        break;
      }
      if (peek() == '\\' && peek(1) == '\\') {
        pos += 2;
        skipSpaces();
        if (!eof && peek() == '[') {
          _parseOptionalBracketGroup();
        }
        continue;
      }
      if (peek() == '&') {
        pos++;
        continue;
      }
      if (pos == prevPos) {
        pos++;
      }
      break;
    }
    return rows.isEmpty ? const _MathToken('') : _MathSubstack(rows);
  }

  String _parseDelimiterToken() {
    skipSpaces();
    if (eof) return '.';
    final ch = peek();
    if (ch != '\\') {
      pos++;
      return ch;
    }
    pos++; // '\'
    if (eof) return '.';
    if (!_isLetter(peek())) {
      final c = peek();
      pos++;
      if (c == '|') return '‖';
      return c;
    }
    final start = pos;
    while (!eof && _isLetter(peek())) {
      pos++;
    }
    final name = src.substring(start, pos);
    return _kLatexSymbols[name] ?? '.';
  }

  _MathNode _parseEnvironment(String envName) {
    // Optional column spec on \begin{array}{ccc}
    if (envName == 'array' || envName == 'subarray') {
      skipSpaces();
      if (!eof && peek() == '{') {
        _parseRawBracedString();
      }
    }
    final endTag = '\\end{$envName}';
    final rows = <List<_MathNode>>[];
    var currentRow = <_MathNode>[];

    while (!eof) {
      skipSpaces();
      if (eof) break;
      if (src.startsWith(endTag, pos)) {
        pos += endTag.length;
        break;
      }
      if (_budget.exhausted) {
        if (currentRow.isNotEmpty) {
          rows.add(currentRow);
          currentRow = <_MathNode>[];
        }
        rows.add(const <_MathNode>[_MathToken('…')]);
        _skipMatrixRest(envName, stopOnRowEnd: false);
        break;
      }
      if (rows.length >= _kMaxMatrixRows) {
        // Record one overflow sentinel row so _buildMatrix displays row-truncation ellipsis.
        rows.add(const <_MathNode>[_MathToken('…')]);
        _skipMatrixRest(envName, stopOnRowEnd: false);
        break;
      }
      if (currentRow.length >= _kMaxMatrixCols) {
        // Record one overflow sentinel cell so _buildMatrix displays col-truncation ellipsis.
        currentRow.add(const _MathToken('…'));
        _skipMatrixRest(envName, stopOnRowEnd: true);
      } else {
        final cellNodes = _parseSequence(
          stopOnBrace: false,
          stopOnMatrixSep: true,
          stopOnEndEnv: true,
        );
        currentRow.add(_collapse(cellNodes));
      }
      skipSpaces();
      if (eof) break;
      if (src.startsWith(endTag, pos)) {
        pos += endTag.length;
        break;
      }
      if (peek() == '&') {
        pos++;
        continue;
      }
      if (peek() == '\\' && peek(1) == '\\') {
        pos += 2;
        // Optional row spacing e.g. \\[4pt]
        skipSpaces();
        if (!eof && peek() == '[') {
          _parseOptionalBracketGroup();
        }
        rows.add(currentRow);
        currentRow = <_MathNode>[];
        continue;
      }
      // Safety progress guard
      if (src.startsWith(r'\end{', pos)) {
        pos += 4;
        _parseRawBracedString();
        break;
      }
      break;
    }
    if (currentRow.isNotEmpty &&
        !(currentRow.length == 1 &&
            currentRow.first is _MathToken &&
            (currentRow.first as _MathToken).text.isEmpty &&
            rows.isNotEmpty)) {
      rows.add(currentRow);
    }
    if (rows.isEmpty) return const _MathToken('');

    final (leftD, rightD) = switch (envName) {
      'pmatrix' => ('(', ')'),
      'bmatrix' => ('[', ']'),
      'Bmatrix' => ('{', '}'),
      'vmatrix' => ('|', '|'),
      'Vmatrix' => ('‖', '‖'),
      'cases' || 'dcases' => ('{', '.'),
      _ => ('', ''),
    };
    return _MathMatrix(
      rows,
      leftDelim: leftD,
      rightDelim: rightD,
      isCases: envName == 'cases' || envName == 'dcases',
      isAligned: envName.startsWith('align') || envName.startsWith('split') || envName == 'eqnarray',
    );
  }

  static _MathNode _applyFontStyle(
    _MathNode node,
    _MathFontStyle style, {
    int depth = 0,
  }) {
    if (depth >= _kMaxRenderRecursionDepth) {
      return const _MathToken('…');
    }
    if (node is _MathToken) {
      return _MathToken(
        node.text,
        fontStyle: style,
        isBinaryOrRel: node.isBinaryOrRel,
        isBigOp: node.isBigOp,
        isIntegral: node.isIntegral,
      );
    }
    if (node is _MathRow) {
      return _MathRow([
        for (final c in node.children) _applyFontStyle(c, style, depth: depth + 1),
      ]);
    }
    return node;
  }
}

Widget _buildNode(_MathNode node, _MathRenderContext ctx) {
  if (ctx.depth > _kMaxRenderDepth || ctx.recursionDepth > _kMaxRenderRecursionDepth) {
    return Text('…', style: TextStyle(fontSize: ctx.fontSize, color: ctx.color));
  }
  return switch (node) {
    _MathRow(:final children) => _buildRow(children, ctx),
    _MathSpace(:final em) => em <= 0
        ? const SizedBox.shrink()
        : SizedBox(width: ctx.fontSize * em),
    _MathToken() => _buildToken(node, ctx),
    _MathFraction() => _buildFraction(node, ctx),
    _MathSqrt() => _buildSqrt(node, ctx),
    _MathScripts() => _buildScripts(node, ctx),
    _MathDelimited() => _buildDelimited(node, ctx),
    _MathAccent() => _buildAccent(node, ctx),
    _MathSubstack() => _buildSubstack(node, ctx),
    _MathColored() => _buildColored(node, ctx),
    _MathMatrix() => _buildMatrix(node, ctx),
  };
}

Widget _buildRow(List<_MathNode> children, _MathRenderContext ctx) {
  if (children.isEmpty) return const SizedBox.shrink();
  final childCtx = ctx.descend();
  if (children.length == 1) return _buildNode(children.first, childCtx);
  final widgets = <Widget>[];
  for (var i = 0; i < children.length; i++) {
    final child = children[i];
    if (child is _MathSpace && child.em <= 0) continue;
    widgets.add(_buildNode(child, childCtx));
  }
  if (widgets.isEmpty) return const SizedBox.shrink();
  if (widgets.length == 1) return widgets.first;
  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.center,
    children: widgets,
  );
}

Widget _buildToken(_MathToken tok, _MathRenderContext ctx) {
  if (tok.text.isEmpty) return const SizedBox.shrink();

  if (tok.isIntegral) {
    final scale = ctx.displayStyle ? 1.55 : 1.18;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: ctx.fontSize * 0.06),
      child: Text(
        tok.text,
        style: TextStyle(
          fontSize: ctx.fontSize * scale,
          height: 1.05,
          color: ctx.color,
          fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
        ),
      ),
    );
  }

  if (tok.isBigOp) {
    final isSymbolOp = tok.text.runes.length == 1 && tok.text.codeUnitAt(0) > 127;
    final scale = isSymbolOp ? (ctx.displayStyle ? 1.44 : 1.14) : 1.0;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: ctx.fontSize * 0.08),
      child: Text(
        tok.text,
        style: TextStyle(
          fontSize: ctx.fontSize * scale,
          fontWeight: isSymbolOp ? FontWeight.w400 : FontWeight.w500,
          height: 1.08,
          color: ctx.color,
          fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
        ),
      ),
    );
  }

  final style = switch (tok.fontStyle) {
    _MathFontStyle.italic => TextStyle(
        fontSize: ctx.fontSize,
        fontStyle: FontStyle.italic,
        height: 1.18,
        color: ctx.color,
        fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
      ),
    _MathFontStyle.bold => TextStyle(
        fontSize: ctx.fontSize,
        fontWeight: FontWeight.w700,
        height: 1.18,
        color: ctx.color,
        fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
      ),
    _MathFontStyle.boldItalic => TextStyle(
        fontSize: ctx.fontSize,
        fontWeight: FontWeight.w700,
        fontStyle: FontStyle.italic,
        height: 1.18,
        color: ctx.color,
        fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
      ),
    _MathFontStyle.monospace => TextStyle(
        fontSize: ctx.fontSize * 0.92,
        fontFamily: 'monospace',
        height: 1.18,
        color: ctx.color,
      ),
    _MathFontStyle.uprightText => TextStyle(
        fontSize: ctx.fontSize * 0.96,
        fontWeight: FontWeight.w500,
        height: 1.18,
        color: ctx.color,
      ),
    _MathFontStyle.normal => TextStyle(
        fontSize: ctx.fontSize,
        height: 1.18,
        color: ctx.color,
        fontFamilyFallback: const ['Georgia', 'Times New Roman', 'serif'],
      ),
  };

  final hasCjkUpright = tok.fontStyle == _MathFontStyle.uprightText &&
      GrassBagLatexMath._kCjkRe.hasMatch(tok.text);
  final hPad = (tok.isBinaryOrRel && ctx.depth == 0)
      ? ctx.fontSize * 0.16
      : (tok.isBinaryOrRel
          ? ctx.fontSize * 0.08
          : (hasCjkUpright ? ctx.fontSize * 0.08 : 0.0));

  if (hPad > 0) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: hPad),
      child: Text(tok.text, style: style),
    );
  }
  return Text(tok.text, style: style);
}

Widget _buildFraction(_MathFraction frac, _MathRenderContext ctx) {
  final useDisplay = ctx.displayStyle || frac.forceDisplay;
  final childCtx = ctx.smaller(
    factor: useDisplay ? 0.88 : 0.76,
    display: false,
  );
  final numW = _buildNode(frac.numerator, childCtx);
  final denW = _buildNode(frac.denominator, childCtx);

  Widget core = IntrinsicWidth(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: numW,
        ),
        if (frac.hasRule)
          Container(
            height: math.max(1.0, ctx.fontSize * 0.072),
            margin: const EdgeInsets.symmetric(vertical: 1.6),
            color: ctx.color.withValues(alpha: 0.88),
          )
        else
          SizedBox(height: ctx.fontSize * 0.16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: denW,
        ),
      ],
    ),
  );

  if (frac.leftDelim != null || frac.rightDelim != null) {
    core = _wrapWithStretchyDelimiters(
      core,
      frac.leftDelim ?? '.',
      frac.rightDelim ?? '.',
      ctx,
    );
  }

  return Padding(
    padding: EdgeInsets.symmetric(horizontal: ctx.fontSize * 0.12, vertical: 1),
    child: core,
  );
}

Widget _buildSqrt(_MathSqrt node, _MathRenderContext ctx) {
  final radicandCtx = ctx.smaller(factor: 0.95, display: ctx.displayStyle);
  final radicandW = _buildNode(node.radicand, radicandCtx);
  final strokeWidth = math.max(1.1, ctx.fontSize * 0.075);
  final radicalWidth = math.max(10.0, ctx.fontSize * 0.68);

  final radicalBox = IntrinsicHeight(
    child: Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CustomPaint(
          size: Size(radicalWidth, 0),
          painter: _RadicalSignPainter(
            color: ctx.color,
            strokeWidth: strokeWidth,
          ),
        ),
        Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: ctx.color, width: strokeWidth),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(2.5, 2.0, 3.0, 0.5),
          child: radicandW,
        ),
      ],
    ),
  );

  if (node.index == null) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1.5, vertical: 1),
      child: radicalBox,
    );
  }

  final idxCtx = ctx.smaller(factor: 0.60, display: false);
  final idxW = _buildNode(node.index!, idxCtx);
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 1.5, vertical: 1),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Transform.translate(
          offset: Offset(ctx.fontSize * 0.22, -ctx.fontSize * 0.08),
          child: idxW,
        ),
        radicalBox,
      ],
    ),
  );
}

Widget _buildScripts(_MathScripts node, _MathRenderContext ctx) {
  final baseW = _buildNode(node.base, ctx.descend());
  final scriptCtx = ctx.smaller(factor: 0.68, display: false);
  final supW = node.sup != null ? _buildNode(node.sup!, scriptCtx) : null;
  final subW = node.sub != null ? _buildNode(node.sub!, scriptCtx) : null;

  // Display-mode big operators (\sum, \prod, \lim, \max) or explicit \limits / \underbrace / \overset:
  // stack limits directly above & below!
  final shouldStackVertically = node.forceStackLimits ?? (node.stackLimits && ctx.displayStyle);
  if (shouldStackVertically) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: ctx.fontSize * 0.10, vertical: 1),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (supW != null) supW,
          baseW,
          if (subW != null) subW,
        ],
      ),
    );
  }

  // Simultaneous superscript + subscript (e.g. x_i^2 or \int_a^b): stack 2D vertically on the right!
  if (supW != null && subW != null) {
    final isInt = node.base is _MathToken && (node.base as _MathToken).isIntegral;
    final gap = isInt ? (ctx.displayStyle ? ctx.fontSize * 0.42 : ctx.fontSize * 0.18) : 1.0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        baseW,
        Padding(
          padding: const EdgeInsets.only(left: 0.8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Transform.translate(
                offset: Offset(isInt ? 1.5 : 0, -ctx.fontSize * 0.10),
                child: supW,
              ),
              SizedBox(height: gap),
              Transform.translate(
                offset: Offset(isInt ? -1.0 : 0, ctx.fontSize * 0.08),
                child: subW,
              ),
            ],
          ),
        ),
      ],
    );
  }

  if (supW != null) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        baseW,
        Transform.translate(
          offset: Offset(0.6, -ctx.fontSize * 0.24),
          child: supW,
        ),
      ],
    );
  }

  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      baseW,
      Transform.translate(
        offset: Offset(0.6, ctx.fontSize * 0.20),
        child: subW!,
      ),
    ],
  );
}

Widget _buildDelimited(
  _MathDelimited node,
  _MathRenderContext ctx,
) {
  final segCtx = ctx.descend();
  if (node.middleDelims.isEmpty) {
    final singleW = node.segments.isEmpty
        ? const SizedBox.shrink()
        : _buildNode(node.segments.first, segCtx);
    return _wrapWithStretchyDelimiters(singleW, node.left, node.right, ctx);
  }
  final delimWidth = math.max(6.5, ctx.fontSize * 0.42);
  final strokeWidth = math.max(1.15, ctx.fontSize * 0.078);
  final hasLeft = node.left.isNotEmpty && node.left != '.';
  final hasRight = node.right.isNotEmpty && node.right != '.';
  final children = <Widget>[];
  if (hasLeft) {
    children.add(
      CustomPaint(
        size: Size(node.left == '‖' ? delimWidth * 1.15 : delimWidth, 0),
        painter: _StretchyDelimiterPainter(
          delim: node.left,
          isLeft: true,
          color: ctx.color,
          strokeWidth: strokeWidth,
        ),
      ),
    );
  }
  for (var i = 0; i < node.segments.length; i++) {
    children.add(
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2.0, vertical: 1.0),
        child: Center(child: _buildNode(node.segments[i], segCtx)),
      ),
    );
    if (i < node.middleDelims.length) {
      final mid = node.middleDelims[i];
      if (mid.isNotEmpty && mid != '.') {
        children.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 1.5),
            child: CustomPaint(
              size: Size(mid == '‖' ? delimWidth * 1.15 : delimWidth * 0.85, 0),
              painter: _StretchyDelimiterPainter(
                delim: mid,
                isLeft: true,
                color: ctx.color,
                strokeWidth: strokeWidth,
              ),
            ),
          ),
        );
      }
    }
  }
  if (hasRight) {
    children.add(
      CustomPaint(
        size: Size(node.right == '‖' ? delimWidth * 1.15 : delimWidth, 0),
        painter: _StretchyDelimiterPainter(
          delim: node.right,
          isLeft: false,
          color: ctx.color,
          strokeWidth: strokeWidth,
        ),
      ),
    );
  }
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 1.2),
    child: IntrinsicHeight(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );
}

Widget _buildSubstack(_MathSubstack node, _MathRenderContext ctx) {
  final subCtx = ctx.smaller(factor: 0.88, display: false);
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      for (final r in node.rows)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 0.6),
          child: _buildNode(r, subCtx),
        ),
    ],
  );
}

Color? _resolveLatexColor(String spec, bool isDark) {
  final clean = spec.trim().toLowerCase();
  if (clean.isEmpty) return null;
  if (clean.startsWith('#')) {
    final hex = clean.substring(1);
    if (hex.length == 6) {
      final val = int.tryParse('FF$hex', radix: 16);
      if (val != null) return Color(val);
    } else if (hex.length == 3) {
      final r = hex[0], g = hex[1], b = hex[2];
      final val = int.tryParse('FF$r$r$g$g$b$b', radix: 16);
      if (val != null) return Color(val);
    }
  }
  return switch (clean) {
    'red' || 'crimson' || 'brickred' => isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
    'blue' || 'navy' || 'royalblue' => isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB),
    'green' || 'darkgreen' || 'forestgreen' =>
      isDark ? const Color(0xFF34D399) : const Color(0xFF059669),
    'teal' || 'cyan' => isDark ? const Color(0xFF2DD4BF) : const Color(0xFF0D9488),
    'orange' || 'amber' => isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
    'purple' || 'violet' => isDark ? const Color(0xFFC084FC) : const Color(0xFF7C3AED),
    'magenta' || 'pink' => isDark ? const Color(0xFFF472B6) : const Color(0xFFDB2777),
    'gray' || 'grey' => isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B),
    'brown' => isDark ? const Color(0xFFD97706) : const Color(0xFF92400E),
    _ => null,
  };
}

Widget _buildColored(_MathColored node, _MathRenderContext ctx) {
  final resolved = _resolveLatexColor(node.colorSpec, ctx.tokens.isDark);
  return _buildNode(node.child, resolved != null ? ctx.withColor(resolved) : ctx.descend());
}

Widget _wrapWithStretchyDelimiters(
  Widget bodyW,
  String left,
  String right,
  _MathRenderContext ctx,
) {
  final hasLeft = left.isNotEmpty && left != '.';
  final hasRight = right.isNotEmpty && right != '.';
  if (!hasLeft && !hasRight) return bodyW;

  final delimWidth = math.max(6.5, ctx.fontSize * 0.42);
  final strokeWidth = math.max(1.15, ctx.fontSize * 0.078);

  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 1.2),
    child: IntrinsicHeight(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasLeft)
            CustomPaint(
              size: Size(left == '‖' ? delimWidth * 1.15 : delimWidth, 0),
              painter: _StretchyDelimiterPainter(
                delim: left,
                isLeft: true,
                color: ctx.color,
                strokeWidth: strokeWidth,
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2.0, vertical: 1.0),
            child: Center(child: bodyW),
          ),
          if (hasRight)
            CustomPaint(
              size: Size(right == '‖' ? delimWidth * 1.15 : delimWidth, 0),
              painter: _StretchyDelimiterPainter(
                delim: right,
                isLeft: false,
                color: ctx.color,
                strokeWidth: strokeWidth,
              ),
            ),
        ],
      ),
    ),
  );
}

Widget _buildAccent(_MathAccent acc, _MathRenderContext ctx) {
  final baseW = _buildNode(acc.base, ctx.descend());
  final lineThickness = math.max(1.0, ctx.fontSize * 0.068);

  switch (acc.kind) {
    case 'boxed':
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          border: Border.all(color: ctx.color.withValues(alpha: 0.75), width: lineThickness),
          borderRadius: BorderRadius.circular(4),
        ),
        child: baseW,
      );
    case 'overline':
    case 'bar':
      return IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: lineThickness,
              margin: const EdgeInsets.only(bottom: 1.2),
              color: ctx.color,
            ),
            baseW,
          ],
        ),
      );
    case 'underline':
      return IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            baseW,
            Container(
              height: lineThickness,
              margin: const EdgeInsets.only(top: 1.2),
              color: ctx.color,
            ),
          ],
        ),
      );
    case 'cancel':
    case 'bcancel':
    case 'xcancel':
    case 'sout':
      return CustomPaint(
        foregroundPainter: _CancelStrikePainter(
          kind: acc.kind,
          color: ctx.color.withValues(alpha: 0.82),
          strokeWidth: math.max(1.1, lineThickness * 1.15),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2.0, vertical: 0.5),
          child: baseW,
        ),
      );
    case 'overbrace':
    case 'underbrace':
      final isOver = acc.kind == 'overbrace';
      final braceBar = SizedBox(
        width: double.infinity,
        height: math.max(5.5, ctx.fontSize * 0.36),
        child: CustomPaint(
          painter: _HorizontalCurlyBracePainter(
            pointingUp: isOver,
            color: ctx.color,
            strokeWidth: lineThickness,
          ),
        ),
      );
      return IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: isOver
              ? [braceBar, const SizedBox(height: 1.0), Center(child: baseW)]
              : [Center(child: baseW), const SizedBox(height: 1.0), braceBar],
        ),
      );
    default:
      final glyph = switch (acc.kind) {
        'hat' || 'widehat' => '^',
        'vec' || 'overrightarrow' => '→',
        'tilde' || 'widetilde' => '~',
        'dot' => '·',
        'ddot' => '··',
        _ => '',
      };
      if (glyph.isEmpty) return baseW;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Transform.translate(
            offset: Offset(0, ctx.fontSize * 0.16),
            child: Text(
              glyph,
              style: TextStyle(
                fontSize: ctx.fontSize * 0.72,
                height: 0.65,
                fontWeight: FontWeight.w600,
                color: ctx.color,
              ),
            ),
          ),
          baseW,
        ],
      );
  }
}

Widget _buildMatrix(_MathMatrix mat, _MathRenderContext ctx) {
  var rawMaxCols = 0;
  for (final r in mat.rows) {
    if (r.length > rawMaxCols) rawMaxCols = r.length;
  }
  if (rawMaxCols == 0) return const SizedBox.shrink();

  final rowsTruncated = mat.rows.length > _kMaxMatrixRows;
  final colsTruncated = rawMaxCols > _kMaxMatrixCols;
  final visibleRowCount = rowsTruncated ? _kMaxMatrixRows : mat.rows.length;
  final visibleColCount = colsTruncated ? _kMaxMatrixCols : rawMaxCols;

  final cellCtx = ctx.smaller(factor: 0.92, display: false);
  final tableRows = <TableRow>[];
  for (var rIdx = 0; rIdx < visibleRowCount; rIdx++) {
    final r = mat.rows[rIdx];
    final cells = <Widget>[];
    for (var c = 0; c < visibleColCount; c++) {
      final cellNode = c < r.length ? r[c] : const _MathToken('');
      final align = mat.isCases
          ? Alignment.centerLeft
          : (mat.isAligned
              ? (c.isEven ? Alignment.centerRight : Alignment.centerLeft)
              : Alignment.center);
      cells.add(
        Padding(
          padding: EdgeInsets.only(
            left: (mat.isAligned && c >= 2 && c.isEven) ? 14.0 : (mat.isAligned ? 2.5 : 6.0),
            right: mat.isAligned ? 2.5 : 6.0,
            top: 2.5,
            bottom: 2.5,
          ),
          child: Align(
            alignment: align,
            widthFactor: 1.0,
            child: _buildNode(cellNode, cellCtx),
          ),
        ),
      );
    }
    if (colsTruncated) {
      cells.add(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 2.5),
          child: Align(
            alignment: Alignment.center,
            widthFactor: 1.0,
            child: _buildNode(const _MathToken('⋯'), cellCtx),
          ),
        ),
      );
    }
    tableRows.add(TableRow(children: cells));
  }

  if (rowsTruncated) {
    final ellipsisRow = <Widget>[];
    for (var c = 0; c < visibleColCount; c++) {
      ellipsisRow.add(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 2.5),
          child: Align(
            alignment: Alignment.center,
            widthFactor: 1.0,
            child: c == 0 ? _buildNode(const _MathToken('⋮'), cellCtx) : const SizedBox.shrink(),
          ),
        ),
      );
    }
    if (colsTruncated) {
      ellipsisRow.add(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 2.5),
          child: Align(
            alignment: Alignment.center,
            widthFactor: 1.0,
            child: _buildNode(const _MathToken('⋱'), cellCtx),
          ),
        ),
      );
    }
    tableRows.add(TableRow(children: ellipsisRow));
  }

  final grid = Table(
    defaultColumnWidth: const IntrinsicColumnWidth(),
    defaultVerticalAlignment: TableCellVerticalAlignment.middle,
    children: tableRows,
  );

  return _wrapWithStretchyDelimiters(grid, mat.leftDelim, mat.rightDelim, ctx);
}

class _RadicalSignPainter extends CustomPainter {
  const _RadicalSignPainter({
    required this.color,
    required this.strokeWidth,
  });

  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 0 || size.width <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    final path = Path()
      ..moveTo(0, size.height * 0.58)
      ..lineTo(size.width * 0.24, size.height * 0.48)
      ..lineTo(size.width * 0.54, size.height - strokeWidth * 0.6)
      ..lineTo(size.width, strokeWidth * 0.5);

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _RadicalSignPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.strokeWidth != strokeWidth;
}

class _StretchyDelimiterPainter extends CustomPainter {
  const _StretchyDelimiterPainter({
    required this.delim,
    required this.isLeft,
    required this.color,
    required this.strokeWidth,
  });

  final String delim;
  final bool isLeft;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 0 || size.width <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final w = size.width;
    final h = size.height;
    final top = strokeWidth;
    final bot = h - strokeWidth;
    final xOuter = isLeft ? w * 0.22 : w * 0.78;
    final xInner = isLeft ? w * 0.86 : w * 0.14;

    switch (delim) {
      case '(':
      case ')':
        final path = Path()
          ..moveTo(xInner, top)
          ..cubicTo(xOuter, h * 0.22, xOuter, h * 0.78, xInner, bot);
        canvas.drawPath(path, paint);
      case '[':
      case ']':
        final path = Path()
          ..moveTo(xInner, top)
          ..lineTo(xOuter, top)
          ..lineTo(xOuter, bot)
          ..lineTo(xInner, bot);
        canvas.drawPath(path, paint);
      case '{':
      case '}':
        final midY = h * 0.5;
        final xTip = isLeft ? strokeWidth * 0.8 : w - strokeWidth * 0.8;
        final xSpine = (xOuter + xInner) * 0.5;
        final r = math.min(w * 0.45, h * 0.16);
        final path = Path()
          ..moveTo(xInner, top)
          ..quadraticBezierTo(xSpine, top, xSpine, top + r)
          ..lineTo(xSpine, midY - r)
          ..quadraticBezierTo(xSpine, midY, xTip, midY)
          ..quadraticBezierTo(xSpine, midY, xSpine, midY + r)
          ..lineTo(xSpine, bot - r)
          ..quadraticBezierTo(xSpine, bot, xInner, bot);
        canvas.drawPath(path, paint);
      case '|':
        canvas.drawLine(Offset(w * 0.5, top), Offset(w * 0.5, bot), paint);
      case '‖':
        canvas.drawLine(Offset(w * 0.32, top), Offset(w * 0.32, bot), paint);
        canvas.drawLine(Offset(w * 0.68, top), Offset(w * 0.68, bot), paint);
      case '⟨':
      case '⟩':
        final path = Path()
          ..moveTo(xInner, top)
          ..lineTo(xOuter, h * 0.5)
          ..lineTo(xInner, bot);
        canvas.drawPath(path, paint);
      case '⌈':
      case '⌉':
        final path = Path()
          ..moveTo(xInner, top)
          ..lineTo(xOuter, top)
          ..lineTo(xOuter, bot);
        canvas.drawPath(path, paint);
      case '⌊':
      case '⌋':
        final path = Path()
          ..moveTo(xOuter, top)
          ..lineTo(xOuter, bot)
          ..lineTo(xInner, bot);
        canvas.drawPath(path, paint);
      default:
        canvas.drawLine(Offset(w * 0.5, top), Offset(w * 0.5, bot), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _StretchyDelimiterPainter oldDelegate) =>
      oldDelegate.delim != delim ||
      oldDelegate.isLeft != isLeft ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}

class _CancelStrikePainter extends CustomPainter {
  const _CancelStrikePainter({
    required this.kind,
    required this.color,
    required this.strokeWidth,
  });

  final String kind;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    if (kind == 'sout') {
      final y = size.height * 0.54;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      return;
    }
    if (kind == 'cancel' || kind == 'xcancel') {
      canvas.drawLine(Offset(1, size.height - 1), Offset(size.width - 1, 1), paint);
    }
    if (kind == 'bcancel' || kind == 'xcancel') {
      canvas.drawLine(Offset(1, 1), Offset(size.width - 1, size.height - 1), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CancelStrikePainter oldDelegate) =>
      oldDelegate.kind != kind ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}

class _HorizontalCurlyBracePainter extends CustomPainter {
  const _HorizontalCurlyBracePainter({
    required this.pointingUp,
    required this.color,
    required this.strokeWidth,
  });

  final bool pointingUp;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final w = size.width;
    final h = size.height;
    final midX = w * 0.5;
    final yEnds = pointingUp ? h - strokeWidth * 0.5 : strokeWidth * 0.5;
    final yTip = pointingUp ? strokeWidth * 0.5 : h - strokeWidth * 0.5;
    final ySpine = (yEnds + yTip) * 0.5;
    final r = math.min(h * 0.48, w * 0.14);

    final path = Path()
      ..moveTo(strokeWidth * 0.5, yEnds)
      ..quadraticBezierTo(strokeWidth * 0.5, ySpine, strokeWidth * 0.5 + r, ySpine)
      ..lineTo(math.max(strokeWidth * 0.5 + r, midX - r), ySpine)
      ..quadraticBezierTo(midX, ySpine, midX, yTip)
      ..quadraticBezierTo(midX, ySpine, math.min(w - strokeWidth * 0.5 - r, midX + r), ySpine)
      ..lineTo(w - strokeWidth * 0.5 - r, ySpine)
      ..quadraticBezierTo(w - strokeWidth * 0.5, ySpine, w - strokeWidth * 0.5, yEnds);

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _HorizontalCurlyBracePainter oldDelegate) =>
      oldDelegate.pointingUp != pointingUp ||
      oldDelegate.color != color ||
      oldDelegate.strokeWidth != strokeWidth;
}
