import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/file_preview_sheet.dart';
import '../common/grassbag_sheets.dart';
import '../common/preview_highlight_utils.dart';

/// Active contextual edit-message session shown above the composer pill.
@immutable
class EditingMessageContext {
  const EditingMessageContext({
    required this.turnId,
    required this.originalText,
    required this.stashedDraft,
    this.turnIndex = -1,
    this.forkBeforeTurnId,
    this.isFirstTurn = false,
    this.originalAttachmentCount = 0,
    this.stashedAttachments = const [],
    this.references = const [],
    this.pendingAttachmentsHydration,
  });

  final String turnId;
  final String originalText;
  final String stashedDraft;
  final int turnIndex;
  final String? forkBeforeTurnId;
  final bool isFirstTurn;
  final int originalAttachmentCount;
  final List<ComposerAttachment> stashedAttachments;
  final List<Map<String, dynamic>> references;
  final Future<List<ComposerAttachment>>? pendingAttachmentsHydration;

  bool get canForkBefore => forkBeforeTurnId != null && forkBeforeTurnId!.isNotEmpty;
  bool get canBranchOrRestart => canForkBefore || isFirstTurn;
}

/// Active removable quote reply card docked above the composer TextField (Codex / Telegram feel),
/// keeping the input text clean while serializing to standard Markdown `> ...` on send!
@immutable
class ComposerQuoteContext {
  const ComposerQuoteContext({
    required this.text,
    this.sourceLabel,
    this.turnId,
  });

  final String text;
  final String? sourceLabel;
  final String? turnId;
}

/// Codex-grade composer [TextEditingController] that softly highlights leading `/commands`,
/// `@file` / `@file:L10-L25` / `@session:` mentions, and inline `` `code` `` right inside
/// the input field while strictly preserving CJK IME composing underline ranges.
class GrassBagComposerTextController extends TextEditingController {
  GrassBagComposerTextController({super.text});

  static final RegExp _leadingSlashRe = RegExp(r'^([ \t]*)([/／][^\s/／\u3000，。！？；：、（）【】《》“”"' "'" r']+)');
  static final RegExp _inlineTokenRe = RegExp(
    r'(`[^`\n]+`)|((?:^|[^a-zA-Z0-9._+-])[@＠][^\s\u3000，。！？；：、（）【】《》“”"' "'" r'()\[\]{}<>,;!?]+)',
  );

  @visibleForTesting
  static List<TextSpan> buildStyledSpans(
    String input, {
    TextStyle? baseStyle,
    required Color primaryColor,
    required Color primarySoftBg,
    required Color sessionColor,
    required Color sessionSoftBg,
    required Color codeColor,
    required Color codeSoftBg,
  }) {
    if (input.isEmpty) return const [];
    final spans = <TextSpan>[];
    var pos = 0;

    final slashM = _leadingSlashRe.firstMatch(input);
    if (slashM != null) {
      final ws = slashM.group(1) ?? '';
      final cmd = slashM.group(2) ?? '';
      if (ws.isNotEmpty) {
        spans.add(TextSpan(text: ws, style: baseStyle));
      }
      if (cmd.isNotEmpty) {
        spans.add(
          TextSpan(
            text: cmd,
            style: (baseStyle ?? const TextStyle()).copyWith(
              fontFamily: 'monospace',
              fontWeight: FontWeight.w600,
              color: primaryColor,
              backgroundColor: primarySoftBg,
            ),
          ),
        );
      }
      pos = slashM.end;
    }

    if (pos < input.length) {
      final rest = pos == 0 ? input : input.substring(pos);
      var last = 0;
      for (final m in _inlineTokenRe.allMatches(rest)) {
        final codeToken = m.group(1);
        final mentionFull = m.group(2);
        if (codeToken != null) {
          if (m.start > last) {
            spans.add(TextSpan(text: rest.substring(last, m.start), style: baseStyle));
          }
          spans.add(
            TextSpan(
              text: codeToken,
              style: (baseStyle ?? const TextStyle()).copyWith(
                fontFamily: 'monospace',
                fontSize: baseStyle?.fontSize != null ? baseStyle!.fontSize! - 0.8 : null,
                color: codeColor,
                backgroundColor: codeSoftBg,
              ),
            ),
          );
          last = m.end;
        } else if (mentionFull != null) {
          final atIdx = mentionFull.contains('@')
              ? mentionFull.indexOf('@')
              : mentionFull.indexOf('＠');
          final leadLen = atIdx > 0 ? atIdx : 0;
          final tokenStart = m.start + leadLen;
          if (tokenStart > last) {
            spans.add(TextSpan(text: rest.substring(last, tokenStart), style: baseStyle));
          }
          final tokenText = mentionFull.substring(leadLen);
          final isSession = tokenText.startsWith('@session:') || tokenText.startsWith('＠session:');
          spans.add(
            TextSpan(
              text: tokenText,
              style: (baseStyle ?? const TextStyle()).copyWith(
                fontWeight: FontWeight.w600,
                color: isSession ? sessionColor : primaryColor,
                backgroundColor: isSession ? sessionSoftBg : primarySoftBg,
              ),
            ),
          );
          last = m.end;
        }
      }
      if (last < rest.length) {
        spans.add(TextSpan(text: rest.substring(last), style: baseStyle));
      }
    }
    return spans;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final raw = value.text;
    if (raw.isEmpty) {
      return TextSpan(style: style, text: raw);
    }
    // Fast-path plain text without any `/`, `@`, or backticks -> zero RegExp overhead!
    if (!raw.contains('@') &&
        !raw.contains('＠') &&
        !raw.contains('`') &&
        !raw.trimLeft().startsWith('/') &&
        !raw.trimLeft().startsWith('／')) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final t = GrassBagTokens.of(context);
    final primarySoftBg = t.primary.withValues(alpha: t.isDark ? 0.20 : 0.11);
    final sessionSoftBg = t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.12);
    final codeColor = t.isDark ? t.primaryHi : t.primary;
    final codeSoftBg = t.fill1;

    final composing = value.composing;
    if (!withComposing || !composing.isValid || composing.isCollapsed) {
      return TextSpan(
        style: style,
        children: buildStyledSpans(
          raw,
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
        ),
      );
    }

    // Preserve active CJK IME composing underline strictly without ever splitting composing text!
    final cStart = composing.start.clamp(0, raw.length);
    final cEnd = composing.end.clamp(cStart, raw.length);
    final children = <InlineSpan>[];
    if (cStart > 0) {
      children.addAll(
        buildStyledSpans(
          raw.substring(0, cStart),
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
        ),
      );
    }
    children.add(
      TextSpan(
        text: raw.substring(cStart, cEnd),
        style: (style ?? const TextStyle()).copyWith(decoration: TextDecoration.underline),
      ),
    );
    if (cEnd < raw.length) {
      children.addAll(
        buildStyledSpans(
          raw.substring(cEnd),
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
        ),
      );
    }
    return TextSpan(style: style, children: children);
  }
}

/// Floating bottom thumb-zone Apple iOS 26 Liquid Glass Composer:
/// - Rock-solid spring-animated Floating Liquid Glass '+' Deck directly above composer (NO WebUI, zero mobile clipping!)
/// - True liquid-morphing [GlassMenu] for Steer / Queue / Interrupt while streaming
/// - Concentric geometry (`28pt` outer superellipse, `10pt` inset, `36pt`/`18pt`-radius inner controls)
/// - Animated ghost Context Ring (`TweenAnimationBuilder` sweep)
/// - [GlassMaterializeTransition] on floating scroll-to-bottom droplet
/// - Keyboard <-> '+' deck mutual exclusion & zero keystroke rebuild storm
/// - NO Terminal button in composer bar!
class ChatComposerDock extends ConsumerStatefulWidget {
  const ChatComposerDock({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.onOpenTerminal,
    this.onOpenModelSettings,
    this.onOpenHostSettings,
    this.onMessageSent,
    this.plusOpenNotifier,
    this.onPlusOpenChanged,
    this.showScrollToBottom = false,
    this.showScrollToBottomListenable,
    this.hasNewBelowListenable,
    this.onScrollToBottom,
    this.onJumpPreviousTurn,
    this.onOpenTurnOutline,
    this.onJumpToTurn,
    this.composerHeightNotifier,
    this.suggestionsOpenNotifier,
    this.editingContextNotifier,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onOpenTerminal;
  final VoidCallback? onOpenModelSettings;
  final VoidCallback? onOpenHostSettings;
  final VoidCallback? onMessageSent;
  final ValueNotifier<bool>? plusOpenNotifier;
  final ValueChanged<bool>? onPlusOpenChanged;
  final bool showScrollToBottom;
  final ValueListenable<bool>? showScrollToBottomListenable;
  final ValueListenable<bool>? hasNewBelowListenable;
  final VoidCallback? onScrollToBottom;
  final VoidCallback? onJumpPreviousTurn;
  final VoidCallback? onOpenTurnOutline;
  final ValueChanged<String>? onJumpToTurn;
  final ValueNotifier<double>? composerHeightNotifier;
  final ValueNotifier<bool>? suggestionsOpenNotifier;
  final ValueNotifier<EditingMessageContext?>? editingContextNotifier;

  /// Strictly ranks slash commands by prefix priority so `/p` + Enter picks `/plan` (not `/compact`)
  /// and `/n` + Enter picks `/new` (not `/plan`).
  @visibleForTesting
  static List<SlashCommandItem> rankSlashCommands(
    List<SlashCommandItem> commands,
    String rawQuery,
  ) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) {
      return commands.take(24).toList(growable: false);
    }
    final scored = <({SlashCommandItem item, int rank, int idx})>[];
    final prefixSlash = '/$q';
    for (var i = 0; i < commands.length; i++) {
      final c = commands[i];
      final cmdLow = c.command.toLowerCase();
      final titleLow = c.title.toLowerCase();
      final descLow = c.desc.toLowerCase();
      final catLow = c.category.toLowerCase();
      int rank = -1;
      if (cmdLow == prefixSlash) {
        rank = 0;
      } else if (cmdLow.startsWith(prefixSlash)) {
        rank = 1;
      } else if (cmdLow.contains(':$q') || cmdLow.contains('-$q') || cmdLow.contains('_$q')) {
        rank = 2;
      } else if (cmdLow.contains(q)) {
        rank = 3;
      } else if (titleLow.startsWith(q)) {
        rank = 4;
      } else if (titleLow.contains(q)) {
        rank = 5;
      } else if (descLow.contains(q) || catLow.contains(q)) {
        rank = 6;
      }
      if (rank >= 0) {
        scored.add((item: c, rank: rank, idx: i));
      }
    }
    scored.sort((a, b) {
      final byRank = a.rank.compareTo(b.rank);
      if (byRank != 0) return byRank;
      if (a.rank <= 2) {
        final byLen = a.item.command.length.compareTo(b.item.command.length);
        if (byLen != 0) return byLen;
      }
      return a.idx.compareTo(b.idx);
    });
    return [
      for (var i = 0; i < scored.length && i < 24; i++) scored[i].item,
    ];
  }

  /// Stops mention/command token boundaries cleanly on ASCII whitespace, full-width space,
  /// CJK punctuation, and surrounding brackets/quotes so mid-sentence Chinese completions
  /// (`帮我看下@comp，谢谢`) NEVER swallow or delete trailing prose!
  static bool isMentionBoundaryCodeUnit(int cu) {
    if (cu <= 0x20 || cu == 0x3000) return true;
    switch (cu) {
      case 0x28: // (
      case 0x29: // )
      case 0x5B: // [
      case 0x5D: // ]
      case 0x7B: // {
      case 0x7D: // }
      case 0x3C: // <
      case 0x3E: // >
      case 0x22: // "
      case 0x27: // '
      case 0x2C: // ,
      case 0x3B: // ;
      case 0x21: // !
      case 0x3F: // ?
      case 0xFF0C: // ，
      case 0x3002: // 。
      case 0xFF01: // ！
      case 0xFF1F: // ？
      case 0xFF1B: // ；
      case 0xFF1A: // ：
      case 0x3001: // 、
      case 0xFF08: // （
      case 0xFF09: // ）
      case 0x3010: // 【
      case 0x3011: // 】
      case 0x300A: // 《
      case 0x300B: // 》
      case 0x201C: // “
      case 0x201D: // ”
      case 0x2018: // ‘
      case 0x2019: // ’
      case 0x300C: // 「
      case 0x300D: // 」
      case 0x300E: // 『
      case 0x300F: // 』
        return true;
      default:
        return false;
    }
  }

  @visibleForTesting
  static int findMentionTokenEnd(String raw, int cursor) {
    var end = cursor.clamp(0, raw.length);
    while (end < raw.length) {
      if (isMentionBoundaryCodeUnit(raw.codeUnitAt(end))) break;
      end++;
    }
    return end;
  }

  @visibleForTesting
  static ({String trigger, String query, int start})? detectActiveMentionTrigger(
    String raw,
    int cursor, {
    TextRange composing = TextRange.empty,
  }) {
    final c = cursor.clamp(0, raw.length);
    final beforeCursor = c == raw.length ? raw : raw.substring(0, c);
    if (beforeCursor.isEmpty) return null;
    final hasActiveComposing = composing.isValid && !composing.isCollapsed;
    bool isInsideComposing(int idx) =>
        hasActiveComposing && idx >= composing.start && idx < composing.end;

    // 1. Slash command at start of input (supports both `/` and full-width `／`).
    var firstNonWs = 0;
    while (firstNonWs < beforeCursor.length &&
        (beforeCursor.codeUnitAt(firstNonWs) <= 0x20 ||
            beforeCursor.codeUnitAt(firstNonWs) == 0x3000)) {
      firstNonWs++;
    }
    if (firstNonWs < beforeCursor.length) {
      final leadCu = beforeCursor.codeUnitAt(firstNonWs);
      if (leadCu == 0x2F /* '/' */ || leadCu == 0xFF0F /* '／' */) {
        final querySlice = beforeCursor.substring(firstNonWs + 1);
        var validSlash = true;
        for (var i = 0; i < querySlice.length; i++) {
          final absIdx = firstNonWs + 1 + i;
          final cu = querySlice.codeUnitAt(i);
          if (cu == 0x2F || cu == 0xFF0F) {
            validSlash = false;
            break;
          }
          if (isMentionBoundaryCodeUnit(cu) &&
              !(isInsideComposing(absIdx) && (cu == 0x20 || cu == 0x27))) {
            validSlash = false;
            break;
          }
        }
        if (validSlash) {
          var slashQuery = querySlice.toLowerCase();
          if (hasActiveComposing && composing.end > firstNonWs + 1) {
            slashQuery = slashQuery.replaceAll(' ', '').replaceAll("'", '');
          }
          return (trigger: '/', query: slashQuery, start: firstNonWs);
        }
      }
    }
    // 2. `@` or full-width `＠` anywhere in the sentence (ignoring email addresses like `a@b.com`).
    if (!beforeCursor.contains('@') && !beforeCursor.contains('＠')) {
      return null;
    }
    var scan = beforeCursor.length - 1;
    while (scan >= 0) {
      final cu = beforeCursor.codeUnitAt(scan);
      if (cu == 0x40 /* '@' */ || cu == 0xFF20 /* '＠' */) {
        if (scan > 0) {
          final prev = beforeCursor.codeUnitAt(scan - 1);
          final isEmailPre = (prev >= 0x30 && prev <= 0x39) ||
              (prev >= 0x41 && prev <= 0x5A) ||
              (prev >= 0x61 && prev <= 0x7A) ||
              prev == 0x2E ||
              prev == 0x5F ||
              prev == 0x2B ||
              prev == 0x2D;
          if (isEmailPre) return null;
        }
        var rawQuery = beforeCursor.substring(scan + 1).toLowerCase();
        if (hasActiveComposing && composing.end > scan + 1) {
          rawQuery = rawQuery.replaceAll(' ', '').replaceAll("'", '');
        }
        return (
          trigger: '@',
          query: rawQuery,
          start: scan,
        );
      }
      if (isMentionBoundaryCodeUnit(cu) &&
          !(isInsideComposing(scan) && (cu == 0x20 || cu == 0x27))) {
        return null;
      }
      scan--;
    }
    return null;
  }

  @visibleForTesting
  static List<String> extractPlanSteps(String rawProse) {
    if (rawProse.trim().isEmpty) return const [];
    final lines = rawProse.split('\n');
    final steps = <String>[];
    var inFence = false;
    final numberedRe = RegExp(r'^\s*(\d+)[.)、]\s+(.+)$');
    final bulletRe = RegExp(r'^\s*[-*+]\s+(?:\[[ xX]\]\s+)?(.+)$');
    final numberedOnly = <String>[];
    final bulletsOnly = <String>[];

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        inFence = !inFence;
        continue;
      }
      if (inFence || trimmed.isEmpty) continue;
      final leadingSpaces = rawLine.length - rawLine.trimLeft().length;
      if (leadingSpaces > 3) continue;

      final nm = numberedRe.firstMatch(rawLine);
      if (nm != null) {
        final item = (nm.group(2) ?? '').trim().replaceAll(RegExp(r'\*\*|__|`'), '');
        if (item.length >= 3) numberedOnly.add(item);
        continue;
      }
      final bm = bulletRe.firstMatch(rawLine);
      if (bm != null) {
        final item = (bm.group(1) ?? '').trim().replaceAll(RegExp(r'\*\*|__|`'), '');
        if (item.length >= 3) bulletsOnly.add(item);
      }
    }
    if (numberedOnly.length >= 2) {
      steps.addAll(numberedOnly.take(16));
    } else if (bulletsOnly.length >= 2) {
      steps.addAll(bulletsOnly.take(16));
    }
    return steps;
  }

  /// Returns a contextual parameter hint when the user has typed a slash command followed
  /// by trailing space (e.g. `/compact `, `/goal `, `/model `, `/plan `, `/skill:foo `).
  @visibleForTesting
  static String? slashCommandArgumentHintFor(String rawText) {
    if (rawText.isEmpty || rawText.contains('\n')) return null;
    final m = RegExp(r'^\s*[/／]([a-zA-Z0-9_:.-]+)[ \t]+$').firstMatch(rawText);
    if (m == null) return null;
    final cmd = (m.group(1) ?? '').toLowerCase();
    if (cmd.startsWith('skill:')) {
      return '补充本次技能的执行说明，或直接回车运行';
    }
    return switch (cmd) {
      'compact' => '可选：输入需重点保留的上下文，或直接回车压缩',
      'goal' => '输入长期目标描述，或 pause / resume / clear',
      'model' => '输入模型关键词切换，或退格回车打开模型面板',
      'plan' => '输入规划需求，或输入 on / off 切换计划模式',
      'review' => '可选：输入审查关注点或分支范围，或直接回车审查',
      'memory' => '输入要记住的偏好规则，或查看当前记忆',
      _ => null,
    };
  }

  /// Splits an `@` mention query like `composer:L10-L25`, `foo.dart:42`, or `bar#L5-L12`
  /// into `(query: 'composer', lineSuffix: ':L10-L25')` so search matches the file path
  /// and completion preserves the line-range anchor!
  @visibleForTesting
  static ({String query, String lineSuffix}) splitMentionQueryAndLineAnchor(String rawQuery) {
    final trimmed = rawQuery.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase().startsWith('session:')) {
      return (query: trimmed, lineSuffix: '');
    }
    final m = RegExp(
      r'^(.+?)(?::[lL]?(\d+)(?:\s*-\s*[lL]?(\d+))?|#[lL](\d+)(?:\s*-\s*[lL]?(\d+))?)$',
    ).firstMatch(trimmed);
    if (m == null) {
      return (query: trimmed, lineSuffix: '');
    }
    final baseQuery = (m.group(1) ?? '').trim();
    if (baseQuery.isEmpty) {
      return (query: trimmed, lineSuffix: '');
    }
    final startStr = m.group(2) ?? m.group(4);
    final endStr = m.group(3) ?? m.group(5);
    final start = startStr != null ? int.tryParse(startStr) : null;
    final end = endStr != null ? int.tryParse(endStr) : null;
    if (start == null || start <= 0) {
      return (query: trimmed, lineSuffix: '');
    }
    final suffix = (end != null && end > start) ? ':L$start-L$end' : ':L$start';
    return (query: baseQuery, lineSuffix: suffix);
  }

  static String _extractWordBoundaryInitials(String name) {
    if (name.isEmpty) return '';
    final buf = StringBuffer();
    for (var i = 0; i < name.length; i++) {
      final cu = name.codeUnitAt(i);
      final isAlphaNum =
          (cu >= 0x30 && cu <= 0x39) || (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
      if (!isAlphaNum) continue;
      if (i == 0) {
        buf.writeCharCode(cu | 0x20);
        continue;
      }
      final prev = name.codeUnitAt(i - 1);
      final prevIsSep = prev == 0x5F /* _ */ ||
          prev == 0x2D /* - */ ||
          prev == 0x2F /* / */ ||
          prev == 0x2E /* . */ ||
          prev == 0x20;
      final isCamelTransition =
          (cu >= 0x41 && cu <= 0x5A) && (prev >= 0x61 && prev <= 0x7A);
      if (prevIsSep || isCamelTransition) {
        buf.writeCharCode(cu | 0x20);
      }
    }
    return buf.toString();
  }

  static bool _isSubsequenceLow(String needle, String haystack) {
    var ni = 0;
    for (var hi = 0; hi < haystack.length && ni < needle.length; hi++) {
      if (haystack.codeUnitAt(hi) == needle.codeUnitAt(ni)) {
        ni++;
      }
    }
    return ni == needle.length;
  }

  /// Ranks an `@` mention candidate (`0` = best, `-1` = no match), supporting prefix,
  /// substring, word-boundary acronym initials (e.g. `tpw` -> `turn_process_widget.dart`),
  /// multi-token queries, and fuzzy subsequence matching.
  @visibleForTesting
  static int scoreMentionCandidate(String rawQuery, String path, String label) {
    final q = splitMentionQueryAndLineAnchor(rawQuery).query.trim().toLowerCase();
    if (q.isEmpty) return 0;
    final slash = path.lastIndexOf('/');
    final rawBase = slash >= 0 ? path.substring(slash + 1) : path;
    final pLow = path.toLowerCase();
    final lLow = label.toLowerCase();
    final base = rawBase.toLowerCase();
    if (base.startsWith(q) || lLow.startsWith(q)) return 0;
    if (base.contains(q) || lLow.contains(q)) return 1;
    if (q.length >= 2) {
      final dot = rawBase.lastIndexOf('.');
      final stem = dot > 0 ? rawBase.substring(0, dot) : rawBase;
      final baseInitials = _extractWordBoundaryInitials(stem);
      if (baseInitials.startsWith(q) ||
          (q.length >= 3 && _isSubsequenceLow(q, baseInitials))) {
        return 2;
      }
      final pathInitials = _extractWordBoundaryInitials(path);
      if (pathInitials.endsWith(q) || pathInitials.contains(q)) {
        return 2;
      }
    }
    if (pLow.contains(q)) return 3;
    final tokens = q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (tokens.length > 1) {
      final combined = '$pLow $lLow';
      if (tokens.every(combined.contains)) return 4;
    }
    if (q.length >= 2 &&
        (_isSubsequenceLow(q, base) ||
            _isSubsequenceLow(q, lLow) ||
            _isSubsequenceLow(q, pLow))) {
      return 5;
    }
    return -1;
  }

  @override
  ConsumerState<ChatComposerDock> createState() => _ChatComposerDockState();
}

class _ChatComposerDockState extends ConsumerState<ChatComposerDock>
    with SingleTickerProviderStateMixin {
  final ValueNotifier<int> _suggestionTickNotifier = ValueNotifier<int>(0);
  final ScrollController _suggestionScrollCtrl = ScrollController();
  bool _plusOpen = false;
  bool _streamModeDeckOpen = false;
  bool _takeoverCollapsed = false;
  int _pendingSlideDir = 0;
  String? _lastTakeoverKey;
  bool _hasText = false;
  bool _compactNudgeDismissed = false;
  bool _wasImeComposing = false;
  int _lastImeComposingEndMs = 0;
  bool _editBranchResend = true;
  bool _suppressMentionReopen = false;
  String? _mentionTrigger; // '/' or '@'
  String _mentionQuery = '';
  int _mentionStartOffset = -1;
  int? _dismissedTokenStart;
  String? _dismissedTrigger;
  final ValueNotifier<int> _activeSuggestionIdxNotifier = ValueNotifier<int>(0);
  final ValueNotifier<double> _composerDragY = ValueNotifier<double>(0.0);
  final ScrollController _inputScrollCtrl = ScrollController();
  final UndoHistoryController _undoCtrl = UndoHistoryController();
  double _composerSwipeDownAccum = 0.0;
  double _effortScrubAccum = 0.0;
  bool _submitting = false;
  Timer? _refDebounceTimer;
  Timer? _draftSyncTimer;
  Timer? _clearedUndoTimer;
  ({
    String text,
    ComposerQuoteContext? quote,
    List<Map<String, dynamic>> refs,
    List<ComposerAttachment> attachments,
  })? _clearedDraftUndo;
  int _refReqSeq = 0;
  bool _loadingRefs = false;
  List<Map<String, String>> _remoteRefs = const [];
  final List<Map<String, dynamic>> _pickedReferences = [];
  List<Map<String, dynamic>> _stashedPickedReferences = const [];
  ComposerQuoteContext? _activeQuote;
  ComposerQuoteContext? _stashedQuote;
  bool _hadEditingContext = false;
  bool _forkingForEditSend = false;
  int _lastSeenRenderGen = -1;
  bool _needsRefFetchAfterComposing = false;
  final Map<String, ({Map<String, Set<String>> selected, Map<String, String> custom})>
      _questionDraftsByInteractionId = {};
  bool _keyboardNavigatingSuggestions = false;
  List<SlashCommandItem> _latestCommands = const [];
  List<Map<String, String>> _latestRefs = const [];
  List<WorkspaceFileNode>? _cachedWorkspaceFilesRef;
  List<String> _cachedFlatFilePaths = const [];

  bool get _isDesktopPlatform =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  static bool _isInstantSlashCommand(String command, {required bool isEmptyChat}) {
    // Exclude `/compact` & `/goal` from instant execution so users can pass arguments
    // (e.g. `/compact focus on auth`) and `/p` + Enter never accidentally triggers compaction!
    return const {'/new', '/temp', '/incognito', '/ephemeral', '/plan', '/status'}.contains(command) ||
        (!isEmptyChat && const {'/fork', '/export', '/stop'}.contains(command));
  }

  static ({String filePath, int? startLine, int? endLine}) _parseFileLineRange(String rawPath) {
    final m = RegExp(r'^(.+?):L(\d+)(?:-L?(\d+))?$').firstMatch(rawPath.trim());
    if (m != null) {
      final p = m.group(1) ?? rawPath;
      final start = int.tryParse(m.group(2) ?? '');
      final end = int.tryParse(m.group(3) ?? '');
      return (filePath: p, startLine: start, endLine: end ?? start);
    }
    return (filePath: rawPath.trim(), startLine: null, endLine: null);
  }

  static bool _isDetachedReference(Map<String, dynamic> refItem) =>
      refItem['detached'] == true || refItem['kind'] == 'session';

  void _setStreamModeDeckOpen(bool open) {
    if (_streamModeDeckOpen == open) return;
    if (open && _plusOpen) _setPlusOpen(false);
    setState(() => _streamModeDeckOpen = open);
    _syncSuggestionsNotifier(_mentionTrigger != null || open);
  }

  void _removePickedReference(String path) {
    final idx = _pickedReferences.indexWhere((r) => r['path'] == path);
    final wasDetached = idx >= 0 && _isDetachedReference(_pickedReferences[idx]);
    setState(() {
      _pickedReferences.removeWhere((r) => r['path'] == path);
    });
    if (wasDetached) return;
    final cur = widget.controller.text;
    final tokenWithSpace = '@$path ';
    final tokenBare = '@$path';
    String next = cur;
    if (next.contains(tokenWithSpace)) {
      next = next.replaceFirst(tokenWithSpace, '');
    } else if (next.contains(tokenBare)) {
      next = next.replaceFirst(tokenBare, '');
    }
    if (next != cur) {
      widget.controller.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    }
  }

  void _showEditQueuedDialog(BuildContext context, QueuedMessageItem item) {
    if (!item.canEditText) {
      ref.read(appProvider.notifier).showToast(
            '含附件的消息暂不支持直接修改文字，可点击收回按钮放回输入框重发',
            tone: ToastTone.info,
          );
      return;
    }
    showGrassBagSheet(
      context,
      title: item.mode == 'steer' ? '编辑插话引导' : '编辑排队消息',
      subtitle: item.mode == 'steer' ? '将在当前步骤间隙立即生效' : '修改后将同步更新待发送队列',
      preferredHeight: 260,
      bodyBuilder: (sheetCtx) => _EditQueuedMessageSheetBody(item: item),
    );
  }

  void _insertNewlineAtCursor() {
    final val = widget.controller.value;
    final sel = val.selection;
    final start = sel.isValid ? sel.start : val.text.length;
    final end = sel.isValid ? sel.end : val.text.length;
    final nextText = val.text.replaceRange(start, end, '\n');
    widget.controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + 1),
    );
  }

  void _cancelEditingMessage({bool haptic = false}) {
    final editCtx = widget.editingContextNotifier?.value;
    if (editCtx == null) return;
    if (haptic) GrassBagHaptics.selection();
    widget.editingContextNotifier!.value = null;
    if (editCtx.stashedAttachments.isNotEmpty || ref.read(appProvider).pendingAttachments.isNotEmpty) {
      ref.read(appProvider.notifier).setPendingAttachments(editCtx.stashedAttachments);
    }
    final restore = editCtx.stashedDraft;
    widget.controller.value = TextEditingValue(
      text: restore,
      selection: TextSelection.collapsed(offset: restore.length),
    );
    _flushDraftSync();
  }

  void _onEditingContextChanged() {
    final editCtx = widget.editingContextNotifier?.value;
    if (editCtx != null) {
      if (!_hadEditingContext) {
        _stashedPickedReferences = [
          for (final r in _pickedReferences) Map<String, dynamic>.from(r),
        ];
        _stashedQuote = _activeQuote;
      }
      _hadEditingContext = true;
      final hydrated = <Map<String, dynamic>>[];
      for (final raw in editCtx.references) {
        final p = (raw['path'] ?? '').toString().trim();
        if (p.isEmpty) continue;
        final kind = (raw['kind'] ?? 'file').toString();
        hydrated.add({
          'kind': kind,
          'path': p,
          if ((raw['label'] ?? '').toString().isNotEmpty) 'label': raw['label'].toString(),
          if (kind == 'session' || !editCtx.originalText.contains('@$p')) 'detached': true,
        });
      }
      if (mounted) {
        setState(() {
          _activeQuote = null;
          _pickedReferences
            ..clear()
            ..addAll(hydrated);
        });
      }
    } else if (_hadEditingContext) {
      _hadEditingContext = false;
      final restored = _stashedPickedReferences;
      final restoredQuote = _stashedQuote;
      _stashedPickedReferences = const [];
      _stashedQuote = null;
      if (mounted && !_submitting) {
        setState(() {
          _activeQuote = restoredQuote;
          _pickedReferences
            ..clear()
            ..addAll(restored);
        });
      }
    }
  }

  KeyEventResult _handleComposerKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (isGrassBagContextMenuOpen) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        dismissActiveGrassBagContextMenu();
      }
      return KeyEventResult.handled;
    }
    // CRITICAL CJK IME guard: NEVER steal ArrowUp/ArrowDown/Escape/Enter while Pinyin/Kana/Hangul
    // composition is active (or within the 110ms post-commit window on macOS/Web/Android IMEs)!
    final composing = widget.controller.value.composing;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final isEnterKey = event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    final isImeComposing = (composing.isValid && !composing.isCollapsed) ||
        event.logicalKey == LogicalKeyboardKey.process ||
        (isEnterKey && (nowMs - _lastImeComposingEndMs) < 110);
    if (isImeComposing) {
      return KeyEventResult.ignored;
    }

    if (_mentionTrigger != null) {
      final count = _mentionTrigger == '/' ? _latestCommands.length : _latestRefs.length;
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _dismissSuggestions();
        return KeyEventResult.handled;
      }
      if (count > 0 && event.logicalKey == LogicalKeyboardKey.arrowDown) {
        if (!_keyboardNavigatingSuggestions) {
          setState(() => _keyboardNavigatingSuggestions = true);
        }
        _activeSuggestionIdxNotifier.value = (_activeSuggestionIdxNotifier.value + 1) % count;
        _scrollActiveSuggestionIntoView();
        return KeyEventResult.handled;
      }
      if (count > 0 && event.logicalKey == LogicalKeyboardKey.arrowUp) {
        if (!_keyboardNavigatingSuggestions) {
          setState(() => _keyboardNavigatingSuggestions = true);
        }
        _activeSuggestionIdxNotifier.value =
            (_activeSuggestionIdxNotifier.value - 1 + count) % count;
        _scrollActiveSuggestionIntoView();
        return KeyEventResult.handled;
      }
      if (count > 0 &&
          event is KeyDownEvent &&
          (event.logicalKey == LogicalKeyboardKey.tab ||
              event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
        final keys = HardwareKeyboard.instance.logicalKeysPressed;
        final shiftPressed = HardwareKeyboard.instance.isShiftPressed ||
            keys.contains(LogicalKeyboardKey.shiftLeft) ||
            keys.contains(LogicalKeyboardKey.shiftRight) ||
            keys.contains(LogicalKeyboardKey.shift);
        if (shiftPressed && event.logicalKey != LogicalKeyboardKey.tab) {
          _insertNewlineAtCursor();
          return KeyEventResult.handled;
        }
        final idx = _activeSuggestionIdxNotifier.value.clamp(0, count - 1);
        final isTab = event.logicalKey == LogicalKeyboardKey.tab;
        if (_mentionTrigger == '/') {
          final cmd = _latestCommands[idx];
          final isEmptyChat = ref.read(appProvider).isEmptyChat;
          final canInstant = _isInstantSlashCommand(cmd.command, isEmptyChat: isEmptyChat);
          _applySuggestion(
            cmd.command,
            executeImmediately: !isTab && canInstant,
          );
        } else {
          final refItem = _latestRefs[idx];
          _applySuggestion(refItem['path'] ?? '', refItem: refItem);
        }
        return KeyEventResult.handled;
      }
    }

    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      if (widget.editingContextNotifier?.value != null) {
        _cancelEditingMessage();
        return KeyEventResult.handled;
      }
      if (_activeQuote != null) {
        HapticFeedback.selectionClick();
        setState(() => _activeQuote = null);
        return KeyEventResult.handled;
      }
    }

    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.keyV) {
      final keys = HardwareKeyboard.instance.logicalKeysPressed;
      final cmdOrCtrl = HardwareKeyboard.instance.isMetaPressed ||
          HardwareKeyboard.instance.isControlPressed ||
          keys.contains(LogicalKeyboardKey.metaLeft) ||
          keys.contains(LogicalKeyboardKey.metaRight) ||
          keys.contains(LogicalKeyboardKey.controlLeft) ||
          keys.contains(LogicalKeyboardKey.controlRight);
      final shift = HardwareKeyboard.instance.isShiftPressed ||
          keys.contains(LogicalKeyboardKey.shiftLeft) ||
          keys.contains(LogicalKeyboardKey.shiftRight);
      final alt = HardwareKeyboard.instance.isAltPressed ||
          keys.contains(LogicalKeyboardKey.altLeft) ||
          keys.contains(LogicalKeyboardKey.altRight);
      if (cmdOrCtrl && !shift && !alt) {
        unawaited(_checkBinaryClipboardOnHardwarePaste());
      }
    }

    // Desktop power-user shortcut: press ArrowUp in an empty composer to quickly edit the last prompt!
    if (_isDesktopPlatform &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.arrowUp &&
        widget.controller.text.isEmpty &&
        widget.editingContextNotifier != null &&
        widget.editingContextNotifier!.value == null) {
      final snap = ref.read(appProvider);
      if (!snap.isStreaming && snap.turns.isNotEmpty) {
        for (var i = snap.turns.length - 1; i >= 0; i--) {
          final turn = snap.turns[i];
          final txt = turn.userMessage?.text.trim() ?? '';
          final attCount = turn.userMessage?.attachments.length ?? 0;
          if (txt.isNotEmpty || attCount > 0) {
            final forkBeforeId = i > 0 ? snap.turns[i - 1].turnId : null;
            final stashedAtts = List<ComposerAttachment>.of(snap.pendingAttachments);
            widget.editingContextNotifier!.value = EditingMessageContext(
              turnId: turn.turnId,
              originalText: txt,
              stashedDraft: '',
              turnIndex: i,
              forkBeforeTurnId: forkBeforeId,
              isFirstTurn: i == 0,
              originalAttachmentCount: attCount,
              stashedAttachments: stashedAtts,
              references: turn.userMessage?.references ?? const [],
            );
            widget.controller.value = TextEditingValue(
              text: txt,
              selection: TextSelection.collapsed(offset: txt.length),
            );
            if (attCount > 0) {
              unawaited(
                ref.read(appProvider.notifier).reconstructTurnAttachments(turn).then((rehydrated) {
                  if (!mounted) return;
                  if (widget.editingContextNotifier?.value?.turnId == turn.turnId) {
                    ref.read(appProvider.notifier).setPendingAttachments(rehydrated);
                  }
                }),
              );
            } else if (stashedAtts.isNotEmpty) {
              ref.read(appProvider.notifier).setPendingAttachments(const []);
            }
            return KeyEventResult.handled;
          }
        }
      }
    }

    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      final keys = HardwareKeyboard.instance.logicalKeysPressed;
      final shiftPressed = HardwareKeyboard.instance.isShiftPressed ||
          keys.contains(LogicalKeyboardKey.shiftLeft) ||
          keys.contains(LogicalKeyboardKey.shiftRight) ||
          keys.contains(LogicalKeyboardKey.shift);
      final altPressed = HardwareKeyboard.instance.isAltPressed ||
          keys.contains(LogicalKeyboardKey.altLeft) ||
          keys.contains(LogicalKeyboardKey.altRight);
      final cmdOrCtrlPressed = HardwareKeyboard.instance.isMetaPressed ||
          HardwareKeyboard.instance.isControlPressed ||
          keys.contains(LogicalKeyboardKey.metaLeft) ||
          keys.contains(LogicalKeyboardKey.metaRight) ||
          keys.contains(LogicalKeyboardKey.controlLeft) ||
          keys.contains(LogicalKeyboardKey.controlRight);

      final enterToSend = ref.read(appProvider).enterToSend;
      if (shiftPressed && cmdOrCtrlPressed && ref.read(appProvider).isStreaming) {
        if (event is KeyDownEvent) {
          unawaited(_submit(mode: 'steer'));
        }
        return KeyEventResult.handled;
      }
      if (enterToSend) {
        if (shiftPressed || altPressed) {
          _insertNewlineAtCursor();
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent) {
          unawaited(_submit());
        }
        return KeyEventResult.handled;
      }
      // When Enter-to-send is OFF: Cmd/Ctrl+Enter sends immediately; Shift+Enter / plain Enter inserts newline.
      if (cmdOrCtrlPressed) {
        if (event is KeyDownEvent) {
          unawaited(_submit());
        }
        return KeyEventResult.handled;
      }
      if (shiftPressed) {
        _insertNewlineAtCursor();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void initState() {
    super.initState();
    _plusOpen = widget.plusOpenNotifier?.value ?? false;
    _hasText = widget.controller.text.trim().isNotEmpty;
    widget.controller.addListener(_onTextChanged);
    widget.focusNode.addListener(_onFocusChanged);
    widget.plusOpenNotifier?.addListener(_onExternalPlusChanged);
    widget.suggestionsOpenNotifier?.addListener(_onExternalSuggestionsChanged);
    widget.editingContextNotifier?.addListener(_onEditingContextChanged);
    if (widget.editingContextNotifier?.value != null) {
      _onEditingContextChanged();
    }
  }

  @override
  void didUpdateWidget(covariant ChatComposerDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
      _hasText = widget.controller.text.trim().isNotEmpty;
    }
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChanged);
      widget.focusNode.addListener(_onFocusChanged);
    }
    if (oldWidget.plusOpenNotifier != widget.plusOpenNotifier) {
      oldWidget.plusOpenNotifier?.removeListener(_onExternalPlusChanged);
      widget.plusOpenNotifier?.addListener(_onExternalPlusChanged);
    }
    if (oldWidget.suggestionsOpenNotifier != widget.suggestionsOpenNotifier) {
      oldWidget.suggestionsOpenNotifier?.removeListener(_onExternalSuggestionsChanged);
      widget.suggestionsOpenNotifier?.addListener(_onExternalSuggestionsChanged);
    }
    if (oldWidget.editingContextNotifier != widget.editingContextNotifier) {
      oldWidget.editingContextNotifier?.removeListener(_onEditingContextChanged);
      widget.editingContextNotifier?.addListener(_onEditingContextChanged);
    }
  }

  @override
  void dispose() {
    _refDebounceTimer?.cancel();
    _draftSyncTimer?.cancel();
    _clearedUndoTimer?.cancel();
    widget.controller.removeListener(_onTextChanged);
    widget.focusNode.removeListener(_onFocusChanged);
    widget.plusOpenNotifier?.removeListener(_onExternalPlusChanged);
    widget.suggestionsOpenNotifier?.removeListener(_onExternalSuggestionsChanged);
    widget.editingContextNotifier?.removeListener(_onEditingContextChanged);
    _suggestionTickNotifier.dispose();
    _activeSuggestionIdxNotifier.dispose();
    _composerDragY.dispose();
    _suggestionScrollCtrl.dispose();
    _inputScrollCtrl.dispose();
    _undoCtrl.dispose();
    super.dispose();
  }

  void _scrollActiveSuggestionIntoView() {
    if (!_suggestionScrollCtrl.hasClients || _suggestionScrollCtrl.positions.length != 1) return;
    final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final itemExtent = (_mentionTrigger == '@' ? 56.0 : 44.0) * scale;
    final targetTop = _activeSuggestionIdxNotifier.value * itemExtent;
    final targetBottom = targetTop + itemExtent;
    final pos = _suggestionScrollCtrl.position;
    if (targetTop < pos.pixels) {
      _suggestionScrollCtrl.animateTo(
        targetTop.clamp(0.0, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOutCubic,
      );
    } else if (targetBottom > pos.pixels + pos.viewportDimension) {
      _suggestionScrollCtrl.animateTo(
        (targetBottom - pos.viewportDimension).clamp(0.0, pos.maxScrollExtent),
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _onExternalSuggestionsChanged() {
    final open = widget.suggestionsOpenNotifier?.value ?? false;
    if (!open) {
      if (_mentionTrigger != null) _dismissSuggestions();
      if (_streamModeDeckOpen) setState(() => _streamModeDeckOpen = false);
    }
  }

  void _syncSuggestionsNotifier(bool open) {
    final n = widget.suggestionsOpenNotifier;
    if (n != null && n.value != open) {
      n.value = open;
    }
  }

  void _dismissSuggestions() {
    _refDebounceTimer?.cancel();
    _refReqSeq++;
    setState(() {
      if (_mentionStartOffset >= 0 && _mentionTrigger != null) {
        _dismissedTokenStart = _mentionStartOffset;
        _dismissedTrigger = _mentionTrigger;
      }
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
      _loadingRefs = false;
      _remoteRefs = const [];
      _keyboardNavigatingSuggestions = false;
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
  }

  void _onExternalPlusChanged() {
    final next = widget.plusOpenNotifier?.value ?? false;
    if (next != _plusOpen) {
      _setPlusOpen(next, fromExternal: true);
    }
  }

  void _setPlusOpen(bool open, {bool fromExternal = false}) {
    if (open && _streamModeDeckOpen) {
      setState(() => _streamModeDeckOpen = false);
    }
    if (open && widget.focusNode.hasFocus) {
      widget.focusNode.unfocus();
    }
    if (_plusOpen == open) return;
    setState(() => _plusOpen = open);
    if (!fromExternal && widget.plusOpenNotifier != null) {
      widget.plusOpenNotifier!.value = open;
    }
    widget.onPlusOpenChanged?.call(open);
  }

  void _togglePlus() {
    _setPlusOpen(!_plusOpen);
  }

  static IconData _effortIconFor(String effortId) => switch (effortId.trim().toLowerCase()) {
        'off' || 'none' => CupertinoIcons.bolt_fill,
        'minimal' => CupertinoIcons.hare_fill,
        'low' => CupertinoIcons.gauge,
        'medium' || 'mid' || 'auto' => CupertinoIcons.sparkles,
        'high' => CupertinoIcons.wand_stars,
        'xhigh' || 'very_high' || 'very-high' || 'max' => CupertinoIcons.flame_fill,
        _ => CupertinoIcons.sparkles,
      };

  void _insertMentionAtCursor() {
    final val = widget.controller.value;
    final cur = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start.clamp(0, cur.length) : cur.length;
    final end = sel.isValid ? sel.end.clamp(start, cur.length) : cur.length;
    final needsLeadSpace = start > 0 &&
        cur.codeUnitAt(start - 1) != 0x20 &&
        cur.codeUnitAt(start - 1) != 0x0A;
    final insert = needsLeadSpace ? ' @' : '@';
    final updated = cur.replaceRange(start, end, insert);
    widget.controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + insert.length),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  Future<bool> _tryPasteClipboardBinaryAttachment({bool showEmptyToast = false}) async {
    final picked = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
    if (!mounted) return false;
    final ctrl = ref.read(appProvider.notifier);
    if (picked != null && picked.bytes.isNotEmpty) {
      final ts = DateTime.now().millisecondsSinceEpoch;
      GrassBagHaptics.confirm();
      ctrl.addPendingAttachment(
        ComposerAttachment(
          id: 'paste-$ts',
          name: picked.name.isNotEmpty ? picked.name : 'clipboard-$ts.png',
          mimeType: picked.mimeType.isNotEmpty ? picked.mimeType : 'image/png',
          sizeBytes: picked.size > 0 ? picked.size : picked.bytes.length,
          bytes: picked.bytes,
        ),
      );
      ctrl.showToast('已从剪贴板添加附件：${picked.name}', tone: ToastTone.ok);
      return true;
    }
    if (showEmptyToast) {
      ctrl.showToast('剪贴板暂无可粘贴的文字或图片', tone: ToastTone.info);
    }
    return false;
  }

  Future<void> _checkBinaryClipboardOnHardwarePaste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    if ((data?.text ?? '').isNotEmpty) return;
    await _tryPasteClipboardBinaryAttachment(showEmptyToast: false);
  }

  Future<void> _pasteClipboardIntoComposer() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text ?? '';
    if (!mounted) return;
    if (raw.isEmpty) {
      await _tryPasteClipboardBinaryAttachment(showEmptyToast: true);
      return;
    }
    final val = widget.controller.value;
    final cur = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start.clamp(0, cur.length) : cur.length;
    final end = sel.isValid ? sel.end.clamp(start, cur.length) : cur.length;
    final updated = cur.replaceRange(start, end, raw);
    widget.controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + raw.length),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  void _clearDraftAndAttachments() {
    final ctrl = ref.read(appProvider.notifier);
    final snap = ref.read(appProvider);
    final prevText = widget.controller.text;
    final prevQuote = _activeQuote;
    final prevRefs = [for (final r in _pickedReferences) Map<String, dynamic>.of(r)];
    final prevAttachments = List<ComposerAttachment>.of(snap.pendingAttachments);
    final hadAnything = prevText.isNotEmpty ||
        prevQuote != null ||
        prevRefs.isNotEmpty ||
        prevAttachments.isNotEmpty;

    if (widget.editingContextNotifier?.value != null) {
      _hadEditingContext = false;
      _stashedPickedReferences = const [];
      _stashedQuote = null;
      widget.editingContextNotifier!.value = null;
    }
    widget.controller.clear();
    _clearedUndoTimer?.cancel();
    setState(() {
      _pickedReferences.clear();
      _activeQuote = null;
      _clearedDraftUndo = hadAnything
          ? (
              text: prevText,
              quote: prevQuote,
              refs: prevRefs,
              attachments: prevAttachments,
            )
          : null;
    });
    for (final att in prevAttachments) {
      ctrl.removePendingAttachment(att.id);
    }
    _flushDraftSync();
    if (hadAnything) {
      _clearedUndoTimer = Timer(const Duration(seconds: 6), () {
        if (mounted && _clearedDraftUndo != null) {
          setState(() => _clearedDraftUndo = null);
        }
      });
    }
  }

  void _restoreClearedDraft() {
    final saved = _clearedDraftUndo;
    if (saved == null) return;
    _clearedUndoTimer?.cancel();
    final ctrl = ref.read(appProvider.notifier);
    setState(() {
      _clearedDraftUndo = null;
      _activeQuote = saved.quote;
      _pickedReferences
        ..clear()
        ..addAll(saved.refs);
    });
    for (final att in saved.attachments) {
      ctrl.addPendingAttachment(att);
    }
    widget.controller.value = TextEditingValue(
      text: saved.text,
      selection: TextSelection.collapsed(offset: saved.text.length),
    );
    _flushDraftSync();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  void _cycleReasoningEffort() {
    final snap = ref.read(appProvider);
    final activeEntry = snap.effectiveActiveModelEntry;
    if (activeEntry == null || activeEntry.efforts.length < 2) return;
    final curId = (snap.modelEffortId.isNotEmpty
            ? snap.modelEffortId
            : activeEntry.defaultEffort)
        .trim()
        .toLowerCase();
    var idx = activeEntry.efforts.indexWhere((e) => e.id.trim().toLowerCase() == curId);
    if (idx < 0) idx = 0;
    final nextOpt = activeEntry.efforts[(idx + 1) % activeEntry.efforts.length];
    GrassBagHaptics.selection();
    if (_plusOpen) _setPlusOpen(false);
    unawaited(ref.read(appProvider.notifier).setReasoningEffort(nextOpt.id));
  }

  void _stepReasoningEffort(int delta) {
    if (delta == 0) return;
    final snap = ref.read(appProvider);
    final activeEntry = snap.effectiveActiveModelEntry;
    if (activeEntry == null || activeEntry.efforts.length < 2) return;
    final curId = (snap.modelEffortId.isNotEmpty
            ? snap.modelEffortId
            : activeEntry.defaultEffort)
        .trim()
        .toLowerCase();
    var idx = activeEntry.efforts.indexWhere((e) => e.id.trim().toLowerCase() == curId);
    if (idx < 0) idx = 0;
    final nextIdx = (idx + delta).clamp(0, activeEntry.efforts.length - 1);
    if (nextIdx == idx) return;
    final nextOpt = activeEntry.efforts[nextIdx];
    GrassBagHaptics.selection();
    if (_plusOpen) _setPlusOpen(false);
    unawaited(ref.read(appProvider.notifier).setReasoningEffort(nextOpt.id));
  }

  void _openExpandedComposerSheet() {
    if (_plusOpen) _setPlusOpen(false);
    if (_streamModeDeckOpen) _setStreamModeDeckOpen(false);
    showGrassBagSheet<void>(
      context,
      title: '长文编辑',
      subtitle: '展开编辑多行内容，实时同步到输入框（⌘/Ctrl+Enter 发送）',
      icon: CupertinoIcons.doc_text_fill,
      expandable: true,
      initialExpanded: true,
      scrollableBody: false,
      bodyBuilder: (sheetCtx) => Consumer(
        builder: (sheetCtx, sheetRef, _) {
          final st = GrassBagTokens.of(sheetCtx);
          final snap = sheetRef.watch(
            appProvider.select(
              (s) => (
                glassTier: s.glassTier,
                isStreaming: s.isStreaming,
                busyEnterMode: s.busyEnterMode,
                hasAttachments: s.pendingAttachments.isNotEmpty,
              ),
            ),
          );
          final editCtx = widget.editingContextNotifier?.value;
          final sendLabel = editCtx != null
              ? ((editCtx.canBranchOrRestart && _editBranchResend)
                  ? (editCtx.isFirstTurn ? '新会话重发' : '分支重发')
                  : '发送修改')
              : (snap.isStreaming
                  ? (snap.busyEnterMode == 'steer' ? '插话发送' : '排队发送')
                  : '发送');
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (editCtx != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Icon(CupertinoIcons.pencil, size: 12.5, color: st.primary),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          '正在编辑历史消息（${_editBranchResend && editCtx.canBranchOrRestart ? (editCtx.isFirstTurn ? '新会话重发' : '分支重发') : '末尾重发'}）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: st.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onKeyEvent: (_, event) {
                    if (event is! KeyDownEvent) return KeyEventResult.ignored;
                    final composing = widget.controller.value.composing;
                    if (composing.isValid && !composing.isCollapsed) {
                      return KeyEventResult.ignored;
                    }
                    final isEnter = event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter;
                    if (isEnter &&
                        (HardwareKeyboard.instance.isMetaPressed ||
                            HardwareKeyboard.instance.isControlPressed)) {
                      final canSendNow =
                          widget.controller.text.trim().isNotEmpty || snap.hasAttachments;
                      if (canSendNow && !_submitting) {
                        Navigator.of(sheetCtx).pop();
                        unawaited(_submit());
                      }
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: ShapeDecoration(
                      color: st.isDark
                          ? Colors.white.withValues(alpha: 0.06)
                          : Colors.white.withValues(alpha: 0.72),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(18),
                        side: BorderSide(color: st.sep, width: 0.7),
                      ),
                    ),
                    child: TextField(
                      controller: widget.controller,
                      undoController: _undoCtrl,
                      autofocus: true,
                      maxLines: null,
                      expands: true,
                      textAlignVertical: TextAlignVertical.top,
                      keyboardType: TextInputType.multiline,
                      textInputAction: TextInputAction.newline,
                      contextMenuBuilder: buildGrassBagEditableContextMenuWithPasteFallback(
                        onEmptyPlainClipboardPaste: () =>
                            _tryPasteClipboardBinaryAttachment(showEmptyToast: true),
                      ),
                      contentInsertionConfiguration: ContentInsertionConfiguration(
                        allowedMimeTypes: const [
                          'image/png',
                          'image/jpeg',
                          'image/webp',
                          'image/gif',
                        ],
                        onContentInserted: (content) {
                          final data = content.data;
                          if (data == null || data.isEmpty) return;
                          final mime = content.mimeType.isNotEmpty
                              ? content.mimeType
                              : 'image/png';
                          final ext = mime.contains('jpeg') || mime.contains('jpg')
                              ? 'jpg'
                              : (mime.contains('webp')
                                  ? 'webp'
                                  : (mime.contains('gif') ? 'gif' : 'png'));
                          final ts = DateTime.now().millisecondsSinceEpoch;
                          ref.read(appProvider.notifier).addPendingAttachment(
                                ComposerAttachment(
                                  id: 'paste-$ts',
                                  name: 'clipboard-$ts.$ext',
                                  mimeType: mime,
                                  sizeBytes: data.length,
                                  bytes: data,
                                ),
                              );
                        },
                      ),
                      style: TextStyle(
                        fontSize: 15,
                        height: 1.5,
                        letterSpacing: -0.1,
                        color: st.text,
                      ),
                      decoration: InputDecoration(
                        hintText: '输入或粘贴多行提示词、代码或日志…',
                        hintStyle: TextStyle(fontSize: 15, color: st.text3),
                        border: InputBorder.none,
                        isDense: true,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: widget.controller,
                builder: (_, val, __) {
                  final len = val.text.length;
                  final lines = val.text.isEmpty ? 0 : '\n'.allMatches(val.text).length + 1;
                  final canSend = val.text.trim().isNotEmpty || snap.hasAttachments;
                  return Row(
                    children: [
                      Text(
                        '$len 字 · $lines 行',
                        style: TextStyle(
                          fontSize: 12,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: st.text3,
                        ),
                      ),
                      const Spacer(),
                      if (val.text.isNotEmpty) ...[
                        GrassBagSecondaryGlassButton(
                          label: '清空',
                          icon: CupertinoIcons.trash,
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          tier: snap.glassTier,
                          insideGlass: true,
                          destructive: true,
                          onTap: () {
                            _clearDraftAndAttachments();
                            Navigator.of(sheetCtx).pop();
                          },
                        ),
                        const SizedBox(width: 8),
                      ],
                      GrassBagSecondaryGlassButton(
                        label: '收起',
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 13),
                        tier: snap.glassTier,
                        insideGlass: true,
                        onTap: () => Navigator.of(sheetCtx).pop(),
                      ),
                      const SizedBox(width: 8),
                      GrassBagPrimaryGlassButton(
                        label: sendLabel,
                        icon: CupertinoIcons.arrow_up,
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        tier: snap.glassTier,
                        insideGlass: true,
                        enabled: canSend && !_submitting,
                        onTap: !canSend
                            ? null
                            : () {
                                Navigator.of(sheetCtx).pop();
                                unawaited(_submit());
                              },
                      ),
                    ],
                  );
                },
              ),
            ],
          );
        },
      ),
    );
  }

  GrassBagLongPressMenuSpec? _buildModelLongPressMenu(BuildContext context) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final host = snap.activeHost;
    final isHostNeedsAuth = !host.isLocal &&
        (host.needsAuth || snap.connectionPhase == ConnectionPhase.needsAuth);
    final isHostConnected = snap.isDshConnected &&
        snap.connectionPhase == ConnectionPhase.connected;
    final hasCachedModelWhileReconnecting =
        snap.connectionPhase == ConnectionPhase.reconnecting && snap.hasAvailableModels;

    if (isHostNeedsAuth) {
      return GrassBagLongPressMenuSpec(
        headerTitle: host.name,
        headerSubtitle: '远程主机待授权',
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '完成主机授权',
            subtitle: '授权后同步可用模型与会话',
            icon: CupertinoIcons.lock_shield_fill,
            accentColor: t.primary,
            onTap: () => showRemoteHostAuthSheet(context, ref, snap.activeHost),
          ),
          GrassBagContextMenuItem(
            label: '切换其他主机',
            icon: CupertinoIcons.desktopcomputer,
            dividerBefore: true,
            onTap: () => showHostQuickSheet(
              context,
              ref,
              onOpenHostSettings: widget.onOpenHostSettings,
            ),
          ),
        ],
      );
    }

    if (!isHostConnected && !hasCachedModelWhileReconnecting) {
      return GrassBagLongPressMenuSpec(
        headerTitle: host.name,
        headerSubtitle: '当前尚未连接到主机',
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '切换或管理主机',
            subtitle: '查看连接状态与在线主机',
            icon: CupertinoIcons.desktopcomputer,
            onTap: () => showHostQuickSheet(
              context,
              ref,
              onOpenHostSettings: widget.onOpenHostSettings,
            ),
          ),
        ],
      );
    }

    final activeEntry = snap.effectiveActiveModelEntry;
    if (activeEntry == null) {
      return GrassBagLongPressMenuSpec(
        headerTitle: '模型与渠道',
        headerSubtitle: '当前主机尚无可用模型',
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '配置模型与渠道',
            subtitle: '添加 API Key 或登录服务商',
            icon: CupertinoIcons.slider_horizontal_3,
            accentColor: t.primary,
            onTap: () {
              if (widget.onOpenModelSettings != null) {
                widget.onOpenModelSettings!();
              } else {
                showModelSheet(
                  context,
                  ref,
                  onOpenModelSettings: widget.onOpenModelSettings,
                );
              }
            },
          ),
        ],
      );
    }

    final supportsReasoning = activeEntry.efforts.isNotEmpty;
    final curEffortId = (snap.modelEffortId.isNotEmpty
            ? snap.modelEffortId
            : activeEntry.defaultEffort)
        .trim()
        .toLowerCase();
    final items = <GrassBagContextMenuItem>[];

    if (supportsReasoning) {
      for (final opt in activeEntry.efforts) {
        final optIdLower = opt.id.trim().toLowerCase();
        final isSelected = optIdLower == curEffortId ||
            (curEffortId.isEmpty && opt.zhLabel == snap.modelEffort);
        final isDefault = activeEntry.defaultEffort.trim().isNotEmpty &&
            optIdLower == activeEntry.defaultEffort.trim().toLowerCase();
        items.add(
          GrassBagContextMenuItem(
            label: opt.zhLabel,
            subtitle: opt.zhSubtitle,
            icon: _effortIconFor(opt.id),
            selected: isSelected,
            badge: isDefault && !isSelected ? '默认' : null,
            trailing: GrassBagEffortDepthBars(
              level: opt.depthLevel,
              activeColor: isSelected ? t.primary : t.text2,
              inactiveColor: t.text3.withValues(alpha: 0.22),
            ),
            onTap: () {
              if (_plusOpen) _setPlusOpen(false);
              unawaited(ctrl.setReasoningEffort(opt.id));
            },
          ),
        );
      }
    }

    // Quick-switch up to 3 other routable models: recently used first, then same provider & other routable groups.
    final otherModels = <ModelCatalogEntry>[];
    final seenKeys = <String>{'${activeEntry.providerId}::${activeEntry.id}'};
    final entryByKey = <String, ModelCatalogEntry>{
      for (final g in snap.modelGroups)
        for (final m in g.models) '${m.providerId}::${m.id}': m,
    };
    for (final rk in snap.recentModelKeys) {
      if (otherModels.length >= 3) break;
      if (seenKeys.contains(rk)) continue;
      final hit = entryByKey[rk];
      if (hit != null) {
        seenKeys.add(rk);
        otherModels.add(hit);
      }
    }
    final sortedGroups = List<ModelCatalogGroup>.of(snap.modelGroups)
      ..sort((a, b) {
        if (a.routable != b.routable) return a.routable ? -1 : 1;
        if (a.id == activeEntry.providerId) return -1;
        if (b.id == activeEntry.providerId) return 1;
        return 0;
      });
    for (final g in sortedGroups) {
      if (!g.routable && otherModels.isNotEmpty) continue;
      for (final m in g.models) {
        final mk = '${m.providerId}::${m.id}';
        if (!seenKeys.add(mk)) continue;
        otherModels.add(m);
        if (otherModels.length >= 3) break;
      }
      if (otherModels.length >= 3) break;
    }

    for (var i = 0; i < otherModels.length; i++) {
      final m = otherModels[i];
      items.add(
        GrassBagContextMenuItem(
          label: m.shortLabel,
          subtitle: m.providerName.isNotEmpty ? m.providerName : m.providerId,
          icon: m.supportsReasoning ? CupertinoIcons.sparkles : CupertinoIcons.cube_box,
          badge: m.supportsReasoning ? '推理' : null,
          dividerBefore: i == 0 && items.isNotEmpty,
          onTap: () {
            if (_plusOpen) _setPlusOpen(false);
            unawaited(
              ctrl.setModel(
                m.name,
                m.shortLabel,
                provider: m.providerId,
                modelId: m.id,
              ),
            );
          },
        ),
      );
    }

    items.add(
      GrassBagContextMenuItem(
        label: '全部模型与渠道…',
        subtitle: '搜索全部模型或配置 API 渠道',
        icon: CupertinoIcons.slider_horizontal_3,
        dividerBefore: items.isNotEmpty,
        onTap: () {
          if (_plusOpen) _setPlusOpen(false);
          showModelSheet(
            context,
            ref,
            onOpenModelSettings: widget.onOpenModelSettings,
          );
        },
      ),
    );

    final providerTag = activeEntry.providerName.trim();
    return GrassBagLongPressMenuSpec(
      headerTitle: activeEntry.name,
      headerSubtitle: supportsReasoning
          ? '${providerTag.isNotEmpty ? '$providerTag · ' : ''}选择思考深度（滑动松手即选）'
          : (providerTag.isNotEmpty ? '$providerTag · 快捷切换模型' : '快捷切换模型'),
      menuWidth: 268.0,
      preferAbove: true,
      items: items,
    );
  }

  GrassBagLongPressMenuSpec _buildPlusLongPressMenu(BuildContext context) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = snap.activePermission;
    final isMobileCameraCapable = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);

    return GrassBagLongPressMenuSpec(
      headerTitle: '快捷操作与模式',
      headerSubtitle: '滑动到目标松手即可触发',
      menuWidth: 264.0,
      preferAbove: true,
      quickActions: [
        GrassBagContextMenuQuickAction(
          label: isMobileCameraCapable ? '相册' : '图片',
          icon: CupertinoIcons.photo_fill,
          accentColor: t.isDark ? const Color(0xFF4CA2F2) : const Color(0xFF2B7FC3),
          onTap: () => ctrl.pickComposerAttachment(source: 'gallery'),
        ),
        if (isMobileCameraCapable)
          GrassBagContextMenuQuickAction(
            label: '拍照',
            icon: CupertinoIcons.camera_fill,
            accentColor: t.isDark ? const Color(0xFF7B87F5) : const Color(0xFF535EC0),
            onTap: () => ctrl.pickComposerAttachment(source: 'camera'),
          ),
        GrassBagContextMenuQuickAction(
          label: '文件',
          icon: CupertinoIcons.doc_fill,
          accentColor: t.isDark ? const Color(0xFF2DC496) : const Color(0xFF2D8A7B),
          onTap: () => ctrl.pickComposerAttachment(source: 'file'),
        ),
        GrassBagContextMenuQuickAction(
          label: '终端',
          icon: CupertinoIcons.chevron_left_slash_chevron_right,
          onTap: widget.onOpenTerminal,
        ),
      ],
      items: [
        GrassBagContextMenuItem(
          label: snap.planMode ? '关闭计划模式' : '开启计划模式',
          subtitle: snap.planMode ? '当前已开启 · 先规划后执行' : '先规划步骤，确认后再执行',
          icon: CupertinoIcons.list_bullet_indent,
          selected: snap.planMode,
          accentColor: t.dusk,
          badge: snap.planMode ? '已开启' : null,
          onTap: () => unawaited(ctrl.setPlanMode(!snap.planMode)),
        ),
        GrassBagContextMenuItem(
          label: '引用工作区文件 (@)',
          subtitle: '插入 @ 快速检索项目文件或对话',
          icon: CupertinoIcons.at,
          onTap: _insertMentionAtCursor,
        ),
        GrassBagContextMenuItem(
          label: '操作权限 · ${perm.name}',
          subtitle: '切换只读、审批或自动放行级别',
          icon: perm.risky
              ? CupertinoIcons.exclamationmark_shield_fill
              : (perm.id == 'read-only'
                  ? CupertinoIcons.lock_shield_fill
                  : CupertinoIcons.checkmark_shield_fill),
          accentColor: perm.risky ? t.warn : null,
          dividerBefore: true,
          onTap: () => showPermissionSheet(context, ref),
        ),
        GrassBagContextMenuItem(
          label: '角色预设 · ${snap.activePreset.name}',
          icon: CupertinoIcons.compass_fill,
          onTap: () => showPresetSheet(context, ref),
        ),
        if (snap.speechConfigured || GrassBagNativeBridge.instance.isAndroidNative)
          GrassBagContextMenuItem(
            label: '语音输入',
            subtitle: '实时听写并插入当前光标位置',
            icon: CupertinoIcons.mic_fill,
            dividerBefore: true,
            onTap: _openVoiceInput,
          ),
      ],
    );
  }

  GrassBagLongPressMenuSpec? _buildSendOrbLongPressMenu(
    BuildContext context, {
    required bool hasText,
  }) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    if (snap.isStopping || _submitting) return null;

    if (snap.isStreaming && !hasText) {
      // Stop orb when streaming with empty input -> short tap stops immediately.
      return null;
    }

    if (snap.isStreaming && hasText) {
      final conv = snap.dshNamespaces.where((n) => n.ns == 'ui-conversation').firstOrNull;
      final busyMode = conv?.value['busyEnter']?.toString().trim().toLowerCase() == 'steer'
          ? 'steer'
          : 'queue';
      return GrassBagLongPressMenuSpec(
        headerTitle: '生成中发送方式',
        headerSubtitle: '滑动选择本次如何介入当前回复',
        menuWidth: 260.0,
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '插话引导',
            subtitle: '立即注入当前正在执行的任务',
            icon: CupertinoIcons.arrow_turn_down_right,
            selected: busyMode == 'steer',
            badge: busyMode == 'steer' ? '默认' : null,
            onTap: () {
              _setStreamModeDeckOpen(false);
              unawaited(_submit(mode: 'steer'));
            },
          ),
          GrassBagContextMenuItem(
            label: '本轮后排队',
            subtitle: '等待当前回复结束后自动发送',
            icon: CupertinoIcons.text_append,
            selected: busyMode != 'steer',
            badge: busyMode != 'steer' ? '默认' : null,
            onTap: () {
              _setStreamModeDeckOpen(false);
              unawaited(_submit(mode: 'queue'));
            },
          ),
          GrassBagContextMenuItem(
            label: '打断并改问',
            subtitle: '立即停止当前回复并发送本条',
            icon: CupertinoIcons.stop_circle_fill,
            destructive: true,
            dividerBefore: true,
            onTap: () {
              _setStreamModeDeckOpen(false);
              unawaited(_submit(mode: 'interrupt'));
            },
          ),
          GrassBagContextMenuItem(
            label: '仅停止当前生成',
            subtitle: '停止回复并保留输入框内容',
            icon: CupertinoIcons.stop_fill,
            onTap: () {
              _setStreamModeDeckOpen(false);
              _flushDraftSync();
              ctrl.cancelStreaming();
            },
          ),
        ],
      );
    }

    if (hasText) {
      return GrassBagLongPressMenuSpec(
        headerTitle: '发送选项',
        headerSubtitle: '长按发送键可切换发送模式',
        menuWidth: 256.0,
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '立即发送',
            subtitle: '按当前模型与设置直接发出',
            icon: CupertinoIcons.arrow_up_circle_fill,
            accentColor: t.primary,
            onTap: () => unawaited(_submit()),
          ),
          if (!snap.planMode)
            GrassBagContextMenuItem(
              label: '以计划模式发送',
              subtitle: '先制定执行方案，经确认后再执行',
              icon: CupertinoIcons.list_bullet_indent,
              accentColor: t.dusk,
              onTap: () {
                unawaited(() async {
                  final ok = await ctrl.setPlanMode(true);
                  if (!mounted) return;
                  if (!ok) {
                    ctrl.showToast('切换计划模式失败，本次未发送（已保留草稿）', tone: ToastTone.warn);
                    return;
                  }
                  await _submit();
                }());
              },
            )
          else
            GrassBagContextMenuItem(
              label: '退出计划并直接发送',
              subtitle: '跳过方案阶段，直接动手执行',
              icon: CupertinoIcons.bolt_fill,
              onTap: () {
                unawaited(() async {
                  final ok = await ctrl.setPlanMode(false);
                  if (!mounted) return;
                  if (!ok) {
                    ctrl.showToast('退出计划模式失败，本次未发送（已保留草稿）', tone: ToastTone.warn);
                    return;
                  }
                  await _submit();
                }());
              },
            ),
          GrassBagContextMenuItem(
            label: snap.enterToSend ? '回车发送：已开启' : '回车发送：已关闭',
            subtitle: snap.enterToSend
                ? '点击改为回车换行（Ctrl/⌘+Enter 发送）'
                : '点击开启按回车键直接发送消息',
            icon: CupertinoIcons.return_icon,
            selected: snap.enterToSend,
            badge: snap.enterToSend ? '开' : '关',
            dividerBefore: true,
            onTap: () {
              final next = !snap.enterToSend;
              ctrl.setEnterToSend(next, persistImmediately: true);
              ctrl.showToast(
                next ? '已开启回车发送（Shift+Enter 换行）' : '已改为回车换行（Ctrl/⌘+Enter 发送）',
                tone: ToastTone.info,
              );
            },
          ),
          GrassBagContextMenuItem(
            label: '展开长文编辑器',
            subtitle: '全屏编辑多行提示词或代码',
            icon: CupertinoIcons.arrow_up_left_arrow_down_right,
            onTap: _openExpandedComposerSheet,
          ),
          GrassBagContextMenuItem(
            label: '清空当前草稿',
            subtitle: '清除文字、引用与附件（支持撤销）',
            icon: CupertinoIcons.trash,
            destructive: true,
            dividerBefore: true,
            onTap: _clearDraftAndAttachments,
          ),
        ],
      );
    }

    return GrassBagLongPressMenuSpec(
      headerTitle: '快捷输入',
      preferAbove: true,
      menuWidth: 252.0,
      items: [
        GrassBagContextMenuItem(
          label: '粘贴剪贴板内容',
          subtitle: '插入剪贴板文字或截图附件',
          icon: CupertinoIcons.doc_on_clipboard,
          onTap: () => unawaited(_pasteClipboardIntoComposer()),
        ),
        if (snap.speechConfigured || GrassBagNativeBridge.instance.isAndroidNative)
          GrassBagContextMenuItem(
            label: '语音输入',
            subtitle: '开始实时语音听写',
            icon: CupertinoIcons.mic_fill,
            onTap: _openVoiceInput,
          ),
        GrassBagContextMenuItem(
          label: snap.enterToSend ? '回车发送：已开启' : '回车发送：已关闭',
          subtitle: snap.enterToSend
              ? '按回车直接发送，点击改为换行'
              : '按回车换行，点击开启回车发送',
          icon: CupertinoIcons.return_icon,
          selected: snap.enterToSend,
          badge: snap.enterToSend ? '开' : '关',
          dividerBefore: true,
          onTap: () {
            final next = !snap.enterToSend;
            ctrl.setEnterToSend(next, persistImmediately: true);
            ctrl.showToast(
              next ? '已开启回车发送（Shift+Enter 换行）' : '已改为回车换行（Ctrl/⌘+Enter 发送）',
              tone: ToastTone.info,
            );
          },
        ),
        GrassBagContextMenuItem(
          label: snap.planMode ? '关闭计划模式' : '开启计划模式',
          icon: CupertinoIcons.list_bullet_indent,
          selected: snap.planMode,
          accentColor: t.dusk,
          onTap: () => unawaited(ctrl.setPlanMode(!snap.planMode)),
        ),
      ],
    );
  }

  void _insertVoiceTranscriptAtCursor(String text) {
    final val = widget.controller.value;
    final cur = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start.clamp(0, cur.length) : cur.length;
    final end = sel.isValid ? sel.end.clamp(start, cur.length) : cur.length;
    final needsLeadSpace = start > 0 &&
        cur.codeUnitAt(start - 1) != 0x20 &&
        cur.codeUnitAt(start - 1) != 0x0A;
    final insert = needsLeadSpace ? ' $text' : text;
    final updated = cur.replaceRange(start, end, insert);
    widget.controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(
        offset: start + insert.length,
      ),
    );
  }

  void _openVoiceInput() {
    if (_plusOpen) _setPlusOpen(false);
    HapticFeedback.selectionClick();
    showVoiceInputSheet(
      context,
      ref,
      existingDraftPreview: widget.controller.text,
      onTranscriptConfirmed: (text) {
        _insertVoiceTranscriptAtCursor(text);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.focusNode.requestFocus();
        });
      },
      onSendDirectly: (text) {
        if (text.trim().isEmpty) return;
        _insertVoiceTranscriptAtCursor(text.trim());
        unawaited(_submit());
      },
    );
  }

  void _showAllowedCommandPrefixesSheet(BuildContext context) {
    final t = GrassBagTokens.of(context);
    showGrassBagSheet<void>(
      context,
      title: '本会话已放行命令前缀',
      subtitle: '匹配以下前缀的命令在本会话内自动放行，可随时逐项收回',
      icon: CupertinoIcons.checkmark_shield_fill,
      preferredHeight: 320,
      bodyBuilder: (sheetCtx) => Consumer(
        builder: (ctx, sheetRef, _) {
          final prefixes =
              sheetRef.watch(appProvider.select((s) => s.sessionAllowedCommandPrefixes));
          final tier = sheetRef.watch(appProvider.select((s) => s.glassTier));
          final ctrl = sheetRef.read(appProvider.notifier);
          if (prefixes.isEmpty) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Text(
                '当前会话暂无已自动放行的命令前缀。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: t.text3),
              ),
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final p in prefixes)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: GrassBagFresnelGlassSurface(
                            borderRadius: 14,
                            innerWell: true,
                            padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                            child: Row(
                              children: [
                                Icon(
                                  CupertinoIcons.chevron_left_slash_chevron_right,
                                  size: 13.5,
                                  color: t.primary,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    p,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.text,
                                    ),
                                  ),
                                ),
                                GrassBagSpringTap(
                                  haptic: true,
                                  onTap: () {
                                    ctrl.revokeAllowedCommandPrefix(p);
                                    if (sheetRef.read(appProvider).sessionAllowedCommandPrefixes.isEmpty) {
                                      Navigator.of(sheetCtx).pop();
                                    }
                                  },
                                  child: GrassBagFresnelGlassSurface(
                                    isPill: true,
                                    innerWell: true,
                                    tintColor: t.errSoft,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 5,
                                    ),
                                    child: Text(
                                      '收回',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.err,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (prefixes.length >= 2) ...[
                const SizedBox(height: 6),
                GrassBagSecondaryGlassButton(
                  label: '全部收回 (${prefixes.length})',
                  icon: CupertinoIcons.trash,
                  height: 40,
                  tier: tier,
                  insideGlass: true,
                  destructive: true,
                  onTap: () {
                    ctrl.clearAllowedCommandPrefixesForActiveSession();
                    Navigator.of(sheetCtx).pop();
                  },
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  bool _suppressDraftSync = false;
  String? _draftScopeHostId;
  String? _draftScopeSessionId;
  bool _hasUnsyncedDraftEdit = false;

  void _flushPendingDraftToOutgoingScope(String? outgoingHostId, String? outgoingSessionId) {
    _draftSyncTimer?.cancel();
    _draftSyncTimer = null;
    if (!_hasUnsyncedDraftEdit || outgoingHostId == null || outgoingHostId.isEmpty) return;
    _hasUnsyncedDraftEdit = false;
    // Never overwrite the outgoing session's saved draft with an edited turn's text!
    final editCtx = widget.editingContextNotifier?.value;
    final draftText = editCtx != null ? editCtx.stashedDraft : widget.controller.text;
    ref.read(appProvider.notifier).setComposerDraftForScope(
          outgoingHostId,
          outgoingSessionId,
          draftText,
        );
  }

  void _setControllerDraftSafely(String draft) {
    _draftSyncTimer?.cancel();
    _draftSyncTimer = null;
    _hasUnsyncedDraftEdit = false;
    if (widget.controller.text == draft) return;
    _suppressDraftSync = true;
    try {
      widget.controller.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
    } finally {
      _suppressDraftSync = false;
    }
    final nextHasText = draft.trim().isNotEmpty;
    var refsPruned = false;
    if (_pickedReferences.isNotEmpty) {
      final beforeLen = _pickedReferences.length;
      _pickedReferences.removeWhere((r) {
        if (_isDetachedReference(r)) return false;
        final p = (r['path'] ?? '').toString();
        return p.isEmpty || !draft.contains('@$p');
      });
      refsPruned = _pickedReferences.length != beforeLen;
    }
    if (nextHasText != _hasText || refsPruned) {
      setState(() => _hasText = nextHasText);
    }
  }

  void _flushDraftSync() {
    _draftSyncTimer?.cancel();
    _draftSyncTimer = null;
    _hasUnsyncedDraftEdit = false;
    if (!mounted || widget.editingContextNotifier?.value != null) return;
    final raw = widget.controller.text;
    final ctrl = ref.read(appProvider.notifier);
    if (ctrl.getComposerDraftForActiveHost() != raw) {
      ctrl.setComposerDraftForActiveHost(raw);
    }
  }

  /// Only rebuilds when empty <-> non-empty OR `/` / `@` trigger state changes,
  /// keeping normal typing at zero unnecessary glass rebuilds or map clones!
  void _onTextChanged() {
    if (_suppressDraftSync) return;
    final val = widget.controller.value;
    final nowComposing = val.composing.isValid && !val.composing.isCollapsed;
    if (_wasImeComposing && !nowComposing) {
      _lastImeComposingEndMs = DateTime.now().millisecondsSinceEpoch;
    }
    _wasImeComposing = nowComposing;
    final raw = val.text;
    if (_clearedDraftUndo != null && raw.isNotEmpty) {
      _clearedUndoTimer?.cancel();
      setState(() => _clearedDraftUndo = null);
    }
    // Debounce draft persistence sync (400ms) so fast typing never clones host draft maps
    // or churns persistence timers on every single keystroke. Skip while editing an earlier
    // turn so the user's stashed unsent draft is NEVER overwritten by the edited message!
    _draftSyncTimer?.cancel();
    if (widget.editingContextNotifier?.value == null) {
      final snap = ref.read(appProvider);
      final draftHostId = snap.activeHostId;
      final draftSessionId = snap.activeSessionId;
      final draftRenderGen = snap.sessionRenderGen;
      _draftScopeHostId = draftHostId;
      _draftScopeSessionId = draftSessionId;
      _hasUnsyncedDraftEdit = true;
      _draftSyncTimer = Timer(const Duration(milliseconds: 400), () {
        if (!mounted || widget.editingContextNotifier?.value != null) return;
        final cur = ref.read(appProvider);
        if (cur.activeHostId != draftHostId || cur.sessionRenderGen != draftRenderGen) {
          return;
        }
        _hasUnsyncedDraftEdit = false;
        final ctrl = ref.read(appProvider.notifier);
        final latest = widget.controller.text;
        if (ctrl.getComposerDraftForActiveHost() != latest) {
          ctrl.setComposerDraftForActiveHost(latest);
        }
      });
    }
    final nextHasText = raw.trim().isNotEmpty;
    final cursor = val.selection.isValid
        ? val.selection.baseOffset.clamp(0, raw.length)
        : raw.length;
    String? nextTrigger;
    var nextQuery = '';
    var nextStart = -1;
    if (!_suppressMentionReopen) {
      final detected = ChatComposerDock.detectActiveMentionTrigger(
        raw,
        cursor,
        composing: val.composing,
      );
      if (detected != null) {
        nextTrigger = detected.trigger;
        nextQuery = detected.query;
        nextStart = detected.start;
      }
    }
    if (_dismissedTokenStart != null) {
      if (cursor < _dismissedTokenStart! || _dismissedTokenStart! >= raw.length) {
        _dismissedTokenStart = null;
        _dismissedTrigger = null;
      } else if (nextTrigger == _dismissedTrigger && nextStart == _dismissedTokenStart) {
        nextTrigger = null;
        nextQuery = '';
        nextStart = -1;
      } else {
        _dismissedTokenStart = null;
        _dismissedTrigger = null;
      }
    }

    if (nextTrigger != '@') {
      _refDebounceTimer?.cancel();
      _loadingRefs = false;
      _needsRefFetchAfterComposing = false;
      if (_remoteRefs.isNotEmpty) {
        _remoteRefs = const [];
      }
    } else if (nowComposing) {
      // Mark deferred fetch so committing a CJK-composed bare `＠` still loads workspace files!
      _needsRefFetchAfterComposing = true;
    } else if (_needsRefFetchAfterComposing ||
        nextQuery != _mentionQuery ||
        _mentionTrigger != '@') {
      _needsRefFetchAfterComposing = false;
      _refDebounceTimer?.cancel();
      final q = ChatComposerDock.splitMentionQueryAndLineAnchor(nextQuery).query;
      final seq = ++_refReqSeq;
      final reqHostId = ref.read(appProvider).activeHostId;
      _loadingRefs = true;
      _refDebounceTimer = Timer(const Duration(milliseconds: 140), () async {
        List<Map<String, String>> refs = const [];
        try {
          refs = await ref.read(appProvider.notifier).fetchSessionReferences(q);
        } catch (_) {
          refs = const [];
        } finally {
          if (mounted &&
              seq == _refReqSeq &&
              _mentionTrigger == '@' &&
              ref.read(appProvider).activeHostId == reqHostId) {
            _loadingRefs = false;
            _remoteRefs = refs;
            _suggestionTickNotifier.value++;
          }
        }
      });
    }

    var refsPruned = false;
    if (_pickedReferences.isNotEmpty) {
      final beforeLen = _pickedReferences.length;
      _pickedReferences.removeWhere((r) {
        if (_isDetachedReference(r)) return false;
        final p = (r['path'] ?? '').toString();
        return p.isEmpty || (!raw.contains('@$p') && !raw.contains('＠$p'));
      });
      refsPruned = _pickedReferences.length != beforeLen;
    }

    final triggerVisibilityOrKindChanged = nextTrigger != _mentionTrigger;
    final queryChanged = nextQuery != _mentionQuery;
    final startChanged = nextStart != _mentionStartOffset;
    if (nextHasText != _hasText || triggerVisibilityOrKindChanged || refsPruned) {
      if (triggerVisibilityOrKindChanged || queryChanged) {
        _activeSuggestionIdxNotifier.value = 0;
      }
      setState(() {
        _hasText = nextHasText;
        _mentionTrigger = nextTrigger;
        _mentionQuery = nextQuery;
        _mentionStartOffset = nextStart;
      });
      _suggestionTickNotifier.value++;
      _syncSuggestionsNotifier(nextTrigger != null);
    } else if (queryChanged || startChanged) {
      // Filtering inside an already-open `/` or `@` popover updates ONLY the popover leaf —
      // ZERO rebuilds of ChatComposerDock, TextField, or Liquid Glass composer chrome!
      if (queryChanged) {
        _activeSuggestionIdxNotifier.value = 0;
      }
      _mentionQuery = nextQuery;
      _mentionStartOffset = nextStart;
      _suggestionTickNotifier.value++;
    }
  }

  static int _findTokenEnd(String raw, int cursor) =>
      ChatComposerDock.findMentionTokenEnd(raw, cursor);

  void _applySuggestion(
    String replacement, {
    bool executeImmediately = false,
    Map<String, String>? refItem,
  }) {
    HapticFeedback.selectionClick();
    final activeTrigger = _mentionTrigger;
    _refDebounceTimer?.cancel();
    _refReqSeq++;
    _loadingRefs = false;
    _suppressMentionReopen = true;
    try {
      if (activeTrigger == '/') {
        final val = widget.controller.value;
        final raw = val.text;
        final cursor = val.selection.isValid
            ? val.selection.baseOffset.clamp(0, raw.length)
            : raw.length;
        final start = (_mentionStartOffset >= 0 && _mentionStartOffset <= cursor)
            ? _mentionStartOffset
            : 0;
        final tokenEnd = _findTokenEnd(raw, cursor);
        final afterToken = raw.substring(tokenEnd);
        final hasNextSpace = afterToken.startsWith(' ');
        final insert = hasNextSpace ? replacement : '$replacement ';
        final updated = raw.replaceRange(start, tokenEnd, insert);
        final nextOffset = (start + insert.length + (hasNextSpace ? 1 : 0)).clamp(0, updated.length);
        widget.controller.value = TextEditingValue(
          text: updated,
          selection: TextSelection.collapsed(offset: nextOffset),
        );
        if (executeImmediately && afterToken.trim().isEmpty) {
          unawaited(_submit());
        }
      } else if (activeTrigger == '@') {
        final isSessionRef = refItem != null && refItem['kind'] == 'session';
        final lineSuffix =
            ChatComposerDock.splitMentionQueryAndLineAnchor(_mentionQuery).lineSuffix;
        final effectiveReplacement = (!isSessionRef &&
                lineSuffix.isNotEmpty &&
                !replacement.contains(':L'))
            ? '$replacement$lineSuffix'
            : replacement;
        final val = widget.controller.value;
        final raw = val.text;
        final cursor = val.selection.isValid
            ? val.selection.baseOffset.clamp(0, raw.length)
            : raw.length;
        final start = (_mentionStartOffset >= 0 && _mentionStartOffset <= cursor)
            ? _mentionStartOffset
            : math.max(
                raw.lastIndexOf('@', cursor > 0 ? cursor - 1 : 0),
                raw.lastIndexOf('＠', cursor > 0 ? cursor - 1 : 0),
              );
        if (start >= 0 && start <= cursor) {
          final tokenEnd = _findTokenEnd(raw, cursor);
          final afterToken = raw.substring(tokenEnd);
          if (isSessionRef) {
            // Session mentions attach as clean titled chips without polluting prose with `@session:<uuid>`!
            final updated = raw.replaceRange(start, tokenEnd, '');
            widget.controller.value = TextEditingValue(
              text: updated,
              selection: TextSelection.collapsed(offset: start.clamp(0, updated.length)),
            );
          } else {
            final hasNextSpace = afterToken.startsWith(' ');
            final insert =
                hasNextSpace ? '@$effectiveReplacement' : '@$effectiveReplacement ';
            final updated = raw.replaceRange(start, tokenEnd, insert);
            final nextOffset =
                (start + insert.length + (hasNextSpace ? 1 : 0)).clamp(0, updated.length);
            widget.controller.value = TextEditingValue(
              text: updated,
              selection: TextSelection.collapsed(offset: nextOffset),
            );
          }
        }
        if (refItem != null && (refItem['path'] ?? '').isNotEmpty) {
          final path = isSessionRef ? refItem['path']! : effectiveReplacement;
          if (!_pickedReferences.any((r) => r['path'] == path)) {
            _pickedReferences.add({
              'kind': refItem['kind'] ?? 'file',
              'path': path,
              if (refItem['label']?.isNotEmpty == true) 'label': refItem['label'],
              if (isSessionRef) 'detached': true,
            });
          }
        }
      }
    } finally {
      _suppressMentionReopen = false;
    }
    setState(() {
      _hasText = widget.controller.text.trim().isNotEmpty;
      _dismissedTokenStart = null;
      _dismissedTrigger = null;
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
      _loadingRefs = false;
      _remoteRefs = const [];
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
  }

  void _triggerQuickInsertToken(String token) {
    HapticFeedback.selectionClick();
    if (_plusOpen) _setPlusOpen(false);
    final val = widget.controller.value;
    final raw = val.text;
    final sel = val.selection;
    if (token == '/') {
      final String next;
      if (raw.startsWith('/')) {
        next = raw;
      } else if (raw.trim().isEmpty) {
        next = '/';
      } else {
        next = '/ $raw';
      }
      widget.controller.value = TextEditingValue(
        text: next,
        selection: const TextSelection.collapsed(offset: 1),
      );
    } else {
      final start = sel.isValid ? sel.start.clamp(0, raw.length) : raw.length;
      final end = sel.isValid ? sel.end.clamp(start, raw.length) : raw.length;
      final needsSpace = start > 0 &&
          raw.codeUnitAt(start - 1) > 0x20 &&
          !ChatComposerDock.isMentionBoundaryCodeUnit(raw.codeUnitAt(start - 1));
      final insert = needsSpace ? ' @' : '@';
      final updated = raw.replaceRange(start, end, insert);
      widget.controller.value = TextEditingValue(
        text: updated,
        selection: TextSelection.collapsed(offset: start + insert.length),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  void _applyExternalComposerInsert(ComposerExternalInsert cmd) {
    if (_plusOpen) _setPlusOpen(false);
    if (_streamModeDeckOpen) _setStreamModeDeckOpen(false);
    if (cmd.filePath != null && cmd.filePath!.trim().isNotEmpty) {
      final path = cmd.filePath!.trim();
      final isSess = cmd.kind == 'session';
      if (!_pickedReferences.any((r) => r['path'] == path)) {
        _pickedReferences.add({
          'kind': cmd.kind,
          'path': path,
          if (cmd.fileLabel != null && cmd.fileLabel!.isNotEmpty) 'label': cmd.fileLabel,
          if (isSess || !cmd.insertIntoText) 'detached': true,
        });
      }
      if (cmd.insertIntoText && !isSess) {
        final val = widget.controller.value;
        final raw = val.text;
        final token = '@$path';
        if (!raw.contains(token)) {
          final sel = val.selection;
          final start = sel.isValid ? sel.start.clamp(0, raw.length) : raw.length;
          final end = sel.isValid ? sel.end.clamp(start, raw.length) : raw.length;
          final needsLead = start > 0 &&
              raw.codeUnitAt(start - 1) != 0x20 &&
              raw.codeUnitAt(start - 1) != 0x0A;
          final after = raw.substring(end);
          final hasNextSpace = after.startsWith(' ');
          final insert = '${needsLead ? ' ' : ''}$token${hasNextSpace ? '' : ' '}';
          final updated = raw.replaceRange(start, end, insert);
          final nextOffset =
              (start + insert.length + (hasNextSpace ? 1 : 0)).clamp(0, updated.length);
          _suppressMentionReopen = true;
          try {
            widget.controller.value = TextEditingValue(
              text: updated,
              selection: TextSelection.collapsed(offset: nextOffset),
            );
          } finally {
            _suppressMentionReopen = false;
          }
        }
      }
      setState(() {
        _hasText = widget.controller.text.trim().isNotEmpty;
      });
      _flushDraftSync();
    }
    if (cmd.quoteText != null && cmd.quoteText!.trim().isNotEmpty) {
      setState(() {
        _activeQuote = ComposerQuoteContext(
          text: cmd.quoteText!.trim(),
          sourceLabel: cmd.quoteSourceLabel,
          turnId: cmd.quoteTurnId,
        );
      });
    }
    if (cmd.requestFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.focusNode.requestFocus();
      });
    }
  }

  List<String> _getFlattenedFilePaths(List<WorkspaceFileNode> nodes) {
    if (identical(_cachedWorkspaceFilesRef, nodes)) {
      return _cachedFlatFilePaths;
    }
    final out = <String>[];
    void walk(List<WorkspaceFileNode> list) {
      for (final n in list) {
        if (!n.isDir) out.add(n.path);
        if (n.children.isNotEmpty) walk(n.children);
      }
    }
    walk(nodes);
    _cachedWorkspaceFilesRef = nodes;
    _cachedFlatFilePaths = out;
    return out;
  }

  void _onFocusChanged() {
    if (widget.focusNode.hasFocus) {
      if (_plusOpen) _setPlusOpen(false);
    } else {
      _flushDraftSync();
      // Popover hygiene: dismiss open mention/stream popovers cleanly on composer blur.
      if (_mentionTrigger != null || _streamModeDeckOpen) {
        _refDebounceTimer?.cancel();
        _refReqSeq++;
        setState(() {
          _mentionTrigger = null;
          _mentionQuery = '';
          _mentionStartOffset = -1;
          _loadingRefs = false;
          _remoteRefs = const [];
          _streamModeDeckOpen = false;
        });
        _activeSuggestionIdxNotifier.value = 0;
        _syncSuggestionsNotifier(false);
      }
    }
  }

  void _resetTransientComposerUi() {
    _refDebounceTimer?.cancel();
    _refReqSeq++;
    _pickedReferences.clear();
    _stashedPickedReferences = const [];
    _activeQuote = null;
    _hadEditingContext = false;
    _cachedWorkspaceFilesRef = null;
    _cachedFlatFilePaths = const [];
    _dismissedTokenStart = null;
    _dismissedTrigger = null;
    _loadingRefs = false;
    _compactNudgeDismissed = false;
    _streamModeDeckOpen = false;
    _takeoverCollapsed = false;
    if (widget.editingContextNotifier?.value != null) {
      widget.editingContextNotifier!.value = null;
    }
    if (mounted) {
      setState(() {
        _submitting = false;
        _hasText = widget.controller.text.trim().isNotEmpty;
        _mentionTrigger = null;
        _mentionQuery = '';
        _mentionStartOffset = -1;
        _remoteRefs = const [];
      });
      _activeSuggestionIdxNotifier.value = 0;
    }
    _syncSuggestionsNotifier(false);
  }

  Future<void> _submit({String mode = 'auto'}) async {
    if (_submitting) return;
    final pendingEditHydration = widget.editingContextNotifier?.value?.pendingAttachmentsHydration;
    if (pendingEditHydration != null) {
      try {
        final hydratedAtts = await pendingEditHydration.timeout(
          const Duration(seconds: 4),
          onTimeout: () => const <ComposerAttachment>[],
        );
        if (!mounted) return;
        if (hydratedAtts.isNotEmpty && ref.read(appProvider).pendingAttachments.isEmpty) {
          ref.read(appProvider.notifier).setPendingAttachments(hydratedAtts);
        }
      } catch (_) {}
    }
    final rawText = widget.controller.text;
    final text = rawText.trim();
    final appSnapshot = ref.read(appProvider);
    final hasAtt = appSnapshot.pendingAttachments.isNotEmpty;
    if (text.isEmpty && !hasAtt) return;
    final ctrl = ref.read(appProvider.notifier);

    if (appSnapshot.isStopping) {
      ctrl.showToast('正在停止上一轮生成，请稍候片刻再发送…', tone: ToastTone.info);
      return;
    }

    // Pre-flight guard: preserve user's draft when local Android engine is still booting
    // or not deployed, host is connecting/reconnecting, remote host awaits auth, or connected DSH has 0 models!
    if (GrassBagNativeBridge.instance.isAndroidNative &&
        appSnapshot.activeHost.isLocal &&
        (appSnapshot.nativeStatusHydrated || appSnapshot.loadingSessions) &&
        !appSnapshot.nativeRuntimeStatus.engineRunning) {
      if (!appSnapshot.nativeStatusHydrated ||
          appSnapshot.nativeRuntimeStatus.engineState == 'starting' ||
          (appSnapshot.runtimeProgressPct > 0 && appSnapshot.runtimeProgressPct < 100)) {
        if (widget.editingContextNotifier?.value == null &&
            (text.isNotEmpty || appSnapshot.pendingAttachments.isNotEmpty)) {
          final bootRefs = _pickedReferences
              .where((r) =>
                  _isDetachedReference(r) ||
                  text.contains('@${r['path']}') ||
                  text.contains('＠${r['path']}'))
              .map((r) => {
                    'kind': r['kind'] ?? 'file',
                    'path': r['path'],
                    if (r['label'] != null && r['label'].toString().isNotEmpty) 'label': r['label'],
                  })
              .toList(growable: false);
          final bootQuote = _activeQuote;
          final bootPrompt = (bootQuote == null || bootQuote.text.trim().isEmpty)
              ? text
              : '${bootQuote.text.trim().split('\n').map((l) => '> $l').join('\n')}${text.isEmpty ? '' : '\n\n$text'}';
          ctrl.queueBootDeferredPrompt(
            bootPrompt,
            mode: mode,
            references: bootRefs.isEmpty ? null : bootRefs,
          );
          ctrl.setComposerDraftForScope(appSnapshot.activeHostId, appSnapshot.activeSessionId, '');
          _suppressDraftSync = true;
          widget.controller.clear();
          _suppressDraftSync = false;
          setState(() {
            _hasText = false;
            _activeQuote = null;
            _pickedReferences.clear();
          });
        } else {
          ctrl.showToast('本机 DSH 引擎正在启动中，已保留输入内容…', tone: ToastTone.info);
        }
        return;
      }
      if (!appSnapshot.nativeRuntimeStatus.initialized) {
        if (appSnapshot.nativeRuntimeStatus.hasBundledRuntimePayloads) {
          ctrl.showToast('正在部署本机运行环境，已保留输入内容…', tone: ToastTone.info);
        }
        unawaited(
          triggerLocalRuntimeBootstrapWithGuard(
            context,
            ref,
            requireConfirmForRemote: true,
            implicitContextHint: '已保留你的输入内容',
          ),
        );
        return;
      }
      ctrl.showToast('正在启动本机 DSH 引擎，已保留输入内容…', tone: ToastTone.info);
      unawaited(ctrl.restartLocalEngine());
      return;
    }
    if (!appSnapshot.isDshConnected &&
        (appSnapshot.connectionPhase == ConnectionPhase.connecting ||
            appSnapshot.connectionPhase == ConnectionPhase.reconnecting ||
            appSnapshot.connectionPhase == ConnectionPhase.bootstrapping)) {
      if (appSnapshot.activeHost.isLocal &&
          widget.editingContextNotifier?.value == null &&
          (text.isNotEmpty || appSnapshot.pendingAttachments.isNotEmpty)) {
        final bootRefs = _pickedReferences
            .where((r) =>
                _isDetachedReference(r) ||
                text.contains('@${r['path']}') ||
                text.contains('＠${r['path']}'))
            .map((r) => {
                  'kind': r['kind'] ?? 'file',
                  'path': r['path'],
                  if (r['label'] != null && r['label'].toString().isNotEmpty) 'label': r['label'],
                })
            .toList(growable: false);
        final bootQuote = _activeQuote;
        final bootPrompt = (bootQuote == null || bootQuote.text.trim().isEmpty)
            ? text
            : '${bootQuote.text.trim().split('\n').map((l) => '> $l').join('\n')}${text.isEmpty ? '' : '\n\n$text'}';
        ctrl.queueBootDeferredPrompt(
          bootPrompt,
          mode: mode,
          references: bootRefs.isEmpty ? null : bootRefs,
        );
        ctrl.setComposerDraftForScope(appSnapshot.activeHostId, appSnapshot.activeSessionId, '');
        _suppressDraftSync = true;
        widget.controller.clear();
        _suppressDraftSync = false;
        setState(() {
          _hasText = false;
          _activeQuote = null;
          _pickedReferences.clear();
        });
      } else {
        ctrl.showToast('正在连接主机，连接成功后可立即发送（已保留输入内容）', tone: ToastTone.info);
      }
      return;
    }
    if (!appSnapshot.activeHost.isLocal &&
        (appSnapshot.activeHost.needsAuth ||
            appSnapshot.connectionPhase == ConnectionPhase.needsAuth)) {
      ctrl.showToast('请先完成远程主机授权，已保留当前输入内容', tone: ToastTone.info);
      showRemoteHostAuthSheet(context, ref, appSnapshot.activeHost);
      return;
    }
    if ((text == '/model' || text == '／model') && !hasAtt) {
      ctrl.setComposerDraftForScope(appSnapshot.activeHostId, appSnapshot.activeSessionId, '');
      _suppressDraftSync = true;
      widget.controller.clear();
      _suppressDraftSync = false;
      setState(() {
        _hasText = false;
        _mentionTrigger = null;
        _mentionQuery = '';
        _mentionStartOffset = -1;
      });
      _syncSuggestionsNotifier(false);
      showModelSheet(context, ref, onOpenModelSettings: widget.onOpenModelSettings);
      return;
    }
    final isSlashPrompt = text.startsWith('/') || text.startsWith('／');
    if (!isSlashPrompt &&
        appSnapshot.isDshConnected &&
        appSnapshot.connectionPhase == ConnectionPhase.connected &&
        appSnapshot.hydratingDomains &&
        !appSnapshot.hasAvailableModels) {
      ctrl.showToast('正在同步可用模型列表，请稍候片刻（已保留输入内容）', tone: ToastTone.info);
      return;
    }
    if (!isSlashPrompt &&
        appSnapshot.isDshConnected &&
        appSnapshot.connectionPhase == ConnectionPhase.connected &&
        !appSnapshot.hasAvailableModels &&
        !appSnapshot.hydratingDomains &&
        appSnapshot.routableProviders.isEmpty) {
      ctrl.showToast('请先登录或配置模型渠道，草稿已保留', tone: ToastTone.info);
      if (widget.onOpenModelSettings != null) {
        widget.onOpenModelSettings!();
      } else {
        showModelSheet(context, ref, onOpenModelSettings: widget.onOpenModelSettings);
      }
      return;
    }

    final startHostId = appSnapshot.activeHostId;
    final startSessionId = appSnapshot.activeSessionId;
    var expectedRenderGen = appSnapshot.sessionRenderGen;
    final editCtx = widget.editingContextNotifier?.value;
    final resolvedEditTurnIdx = editCtx == null
        ? -1
        : (editCtx.turnIndex >= 0
            ? editCtx.turnIndex
            : appSnapshot.turns.indexWhere((t) => t.turnId == editCtx.turnId));
    final shouldBranchEdit = editCtx != null &&
        _editBranchResend &&
        editCtx.canBranchOrRestart &&
        !appSnapshot.isStreaming &&
        resolvedEditTurnIdx >= 0;
    final savedAttachments = shouldBranchEdit
        ? List<ComposerAttachment>.of(appSnapshot.pendingAttachments)
        : const <ComposerAttachment>[];
    // Preserve soft-keyboard focus across keyboard Send and Send-orb tap so users
    // never get their IME collapsed on every message!
    final hadFocus = widget.focusNode.hasFocus;
    HapticFeedback.lightImpact();
    if (_plusOpen) {
      _setPlusOpen(false);
    }
    // Snapshot picked references & quote BEFORE `widget.controller.clear()` triggers `_onTextChanged`.
    final savedRefs = List<Map<String, dynamic>>.of(_pickedReferences);
    final savedQuote = _activeQuote;
    final savedStashedRefs = List<Map<String, dynamic>>.of(_stashedPickedReferences);
    final savedStashedQuote = _stashedQuote;
    final activeRefs = <Map<String, dynamic>>[
      ...savedRefs
          .where((r) =>
              _isDetachedReference(r) ||
              text.contains('@${r['path']}') ||
              text.contains('＠${r['path']}'))
          .map((r) => {
                'kind': r['kind'] ?? 'file',
                'path': r['path'],
                if (r['label'] != null && r['label'].toString().isNotEmpty) 'label': r['label'],
              }),
    ];
    final promptToSend = () {
      if (savedQuote == null || savedQuote.text.trim().isEmpty) return text;
      final runes = savedQuote.text.trim().runes.toList(growable: false);
      final clipped = runes.length > 360
          ? '${String.fromCharCodes(runes.take(360))}…'
          : savedQuote.text.trim();
      final quotedLines = clipped.split('\n').map((l) => '> $l').join('\n');
      return text.isEmpty ? quotedLines : '$quotedLines\n\n$text';
    }();
    // Persist the unconfirmed prompt BEFORE clearing the visual controller so an app kill,
    // crash, offline failure, or RPC error NEVER loses the user's draft!
    if (editCtx == null) {
      ctrl.setComposerDraftForScope(startHostId, startSessionId, rawText);
    }
    _draftSyncTimer?.cancel();
    _draftSyncTimer = null;
    _hasUnsyncedDraftEdit = false;
    _suppressDraftSync = true;
    widget.controller.clear();
    _suppressDraftSync = false;
    if (widget.editingContextNotifier?.value != null) {
      _hadEditingContext = false;
      widget.editingContextNotifier!.value = null;
    }
    if (hadFocus && !widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
    setState(() {
      _submitting = true;
      _hasText = false;
      _activeQuote = null;
      _streamModeDeckOpen = false;
      _dismissedTokenStart = null;
      _dismissedTrigger = null;
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
    if (shouldBranchEdit) {
      _forkingForEditSend = true;
      late final bool branched;
      try {
        branched = await ctrl.branchForEditedTurn(resolvedEditTurnIdx);
      } finally {
        _forkingForEditSend = false;
      }
      if (!mounted) return;
      if (!branched) {
        _pickedReferences
          ..clear()
          ..addAll(savedRefs);
        _stashedPickedReferences = savedStashedRefs;
        _stashedQuote = savedStashedQuote;
        if (savedAttachments.isNotEmpty) {
          ctrl.setPendingAttachments(savedAttachments);
        }
        setState(() {
          _submitting = false;
          _activeQuote = savedQuote;
        });
        _hadEditingContext = true;
        widget.editingContextNotifier?.value = editCtx;
        widget.controller.value = TextEditingValue(
          text: rawText,
          selection: TextSelection.collapsed(offset: rawText.length),
        );
        return;
      }
      expectedRenderGen = ref.read(appProvider).sessionRenderGen;
      _lastSeenRenderGen = expectedRenderGen;
      if (resolvedEditTurnIdx > 0) {
        _flushDraftSync();
      }
    }
    final sent = await ref.read(appProvider.notifier).sendPrompt(
          promptToSend,
          mode: mode,
          references: activeRefs.isEmpty ? null : activeRefs,
          explicitAttachments: savedAttachments.isEmpty ? null : savedAttachments,
        );
    if (!mounted) return;
    final curState = ref.read(appProvider);
    // `sessionRenderGen` stays invariant across Empty Chat -> `pending-session-*` -> real UUID promotion,
    // while switching sessions or hosts ALWAYS increments `sessionRenderGen` — fixing first-turn `sameScope`!
    final sameScope =
        curState.activeHostId == startHostId && curState.sessionRenderGen == expectedRenderGen;
    setState(() => _submitting = false);
    if (!sameScope) {
      // User switched hosts or sessions while sending; never overwrite the new composer.
      if (sent) {
        // Confirmed by server: clear only if the persisted draft still holds our exact sent prompt.
        if (editCtx == null &&
            ctrl.getComposerDraftForScope(startHostId, startSessionId) == rawText) {
          ctrl.setComposerDraftForScope(startHostId, startSessionId, '');
        }
      } else if (rawText.isNotEmpty) {
        final prevDraft = ctrl.getComposerDraftForScope(startHostId, startSessionId);
        if (prevDraft != rawText && !prevDraft.startsWith(rawText)) {
          final saved = prevDraft.trim().isEmpty ? rawText : '$rawText\n\n$prevDraft';
          ctrl.setComposerDraftForScope(startHostId, startSessionId, saved);
        }
        ctrl.showToast('原消息未发送，已保留在原会话草稿中', tone: ToastTone.info);
      }
      return;
    }
    if (sent) {
      _pickedReferences.clear();
      _stashedPickedReferences = const [];
      _stashedQuote = null;
      // Server confirmed receipt: now clear the persisted pre-send draft (while keeping any
      // brand-new text the user already started typing into the composer while in flight!).
      if (editCtx == null) {
        if (startSessionId != curState.activeSessionId) {
          ctrl.setComposerDraftForScope(startHostId, startSessionId, '');
        }
        ctrl.setComposerDraftForScope(
          startHostId,
          curState.activeSessionId,
          widget.controller.text,
        );
      }
      // If the user edited-and-resent in place (without forking/restarting), restore any stashed draft, attachments, refs & quote!
      if (editCtx != null && !shouldBranchEdit) {
        if (editCtx.stashedAttachments.isNotEmpty) {
          ctrl.setPendingAttachments(editCtx.stashedAttachments);
        }
        if (widget.controller.text.isEmpty &&
            (editCtx.stashedDraft.isNotEmpty ||
                savedStashedRefs.isNotEmpty ||
                savedStashedQuote != null)) {
          setState(() {
            _pickedReferences
              ..clear()
              ..addAll(savedStashedRefs);
            _activeQuote = savedStashedQuote;
          });
          if (editCtx.stashedDraft.isNotEmpty) {
            widget.controller.value = TextEditingValue(
              text: editCtx.stashedDraft,
              selection: TextSelection.collapsed(offset: editCtx.stashedDraft.length),
            );
          }
        }
        _flushDraftSync();
      }
      widget.onMessageSent?.call();
    } else if (rawText.isNotEmpty || savedQuote != null) {
      // Never drop user's failed prompt, quote card, or `@` refs even if they started typing while in flight!
      _pickedReferences
        ..clear()
        ..addAll(savedRefs);
      if (savedQuote != null) {
        setState(() => _activeQuote = savedQuote);
      }
      if (editCtx != null && !shouldBranchEdit) {
        _stashedPickedReferences = savedStashedRefs;
        _stashedQuote = savedStashedQuote;
        _hadEditingContext = true;
        widget.editingContextNotifier?.value = editCtx;
      }
      if (rawText.isNotEmpty) {
        final curText = widget.controller.text;
        final restored = curText.isEmpty ? rawText : '$rawText\n\n$curText';
        widget.controller.value = TextEditingValue(
          text: restored,
          selection: TextSelection.collapsed(offset: restored.length),
        );
        if (editCtx == null) {
          ctrl.setComposerDraftForScope(startHostId, curState.activeSessionId, restored);
        }
      }
    }
    if (hadFocus && mounted && !widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next) {
        _flushPendingDraftToOutgoingScope(_draftScopeHostId ?? prev, _draftScopeSessionId);
        _draftScopeHostId = next;
        _draftScopeSessionId = ref.read(appProvider).activeSessionId;
        _setControllerDraftSafely(ref.read(appProvider.notifier).getComposerDraftForActiveHost());
        _resetTransientComposerUi();
      }
    });
    ref.listen<String?>(appProvider.select((s) => s.activeSessionId), (prev, next) {
      if (prev != next) {
        final curSnap = ref.read(appProvider);
        if (_forkingForEditSend) {
          _draftScopeHostId = curSnap.activeHostId;
          _draftScopeSessionId = next;
          _lastSeenRenderGen = curSnap.sessionRenderGen;
          return;
        }
        // Only treat `pending-session-*` -> UUID as an in-place promotion when `sessionRenderGen`
        // didn't increment (user tapping another session mid-create ALWAYS increments `sessionRenderGen`!).
        final sameRenderGen =
            _lastSeenRenderGen < 0 || curSnap.sessionRenderGen == _lastSeenRenderGen;
        final isNewChatPromotion = sameRenderGen &&
            ((prev == null && next != null && next.startsWith('pending-session-')) ||
                (prev != null &&
                    prev.startsWith('pending-session-') &&
                    next != null &&
                    !next.startsWith('pending-session-')));
        _lastSeenRenderGen = curSnap.sessionRenderGen;
        if (!isNewChatPromotion) {
          final curHostId = curSnap.activeHostId;
          _flushPendingDraftToOutgoingScope(_draftScopeHostId ?? curHostId, prev);
          _draftScopeHostId = curHostId;
          _draftScopeSessionId = next;
          _setControllerDraftSafely(ref.read(appProvider.notifier).getComposerDraftForActiveHost());
          _resetTransientComposerUi();
        } else {
          _draftScopeSessionId = next;
        }
      }
    });
    ref.listen<int>(appProvider.select((s) => s.newChatSignal), (prev, next) {
      if (prev != null && prev != next && !_forkingForEditSend) {
        _lastSeenRenderGen = ref.read(appProvider).sessionRenderGen;
        _setControllerDraftSafely(ref.read(appProvider.notifier).getComposerDraftForActiveHost());
        _resetTransientComposerUi();
      }
    });
    ref.listen<int>(appProvider.select((s) => s.draftHydratedSignal), (prev, next) {
      if (prev != null && prev != next) {
        final draft = ref.read(appProvider.notifier).getComposerDraftForActiveHost();
        final activeEdit = widget.editingContextNotifier?.value;
        if (activeEdit != null) {
          // Route recalled / restored queue text into `stashedDraft` so it is never swallowed!
          if (draft.isNotEmpty && draft != activeEdit.stashedDraft) {
            widget.editingContextNotifier!.value = EditingMessageContext(
              turnId: activeEdit.turnId,
              originalText: activeEdit.originalText,
              stashedDraft: draft,
              turnIndex: activeEdit.turnIndex,
              forkBeforeTurnId: activeEdit.forkBeforeTurnId,
              isFirstTurn: activeEdit.isFirstTurn,
              originalAttachmentCount: activeEdit.originalAttachmentCount,
              stashedAttachments: activeEdit.stashedAttachments,
              references: activeEdit.references,
              pendingAttachmentsHydration: activeEdit.pendingAttachmentsHydration,
            );
          }
          return;
        }
        // Protect live typing (including deleting the entire draft!) during cold-start hydration.
        if (_hasUnsyncedDraftEdit) return;
        if (draft.isNotEmpty && draft != widget.controller.text) {
          _setControllerDraftSafely(draft);
        }
      }
    });
    ref.listen<ComposerExternalInsert?>(
      appProvider.select((s) => s.pendingComposerInsert),
      (prev, next) {
        if (next != null && next.seq != prev?.seq) {
          final consumed = ref.read(appProvider.notifier).consumePendingComposerInsert();
          if (consumed != null && mounted) {
            _applyExternalComposerInsert(consumed);
          }
        }
      },
    );
    final state = ref.watch(
      appProvider.select(
        (s) {
          final host = s.activeHost;
          final model = s.effectiveActiveModelEntry;
          return (
            glassTier: s.glassTier,
            activePermission: s.activePermission,
            planMode: s.planMode,
            planReadyProse: (!s.isStreaming &&
                    s.planMode &&
                    s.turns.isNotEmpty &&
                    !s.turns.last.hasError)
                ? s.turns.last.combinedAssistantProse.trim()
                : '',
            speechConfigured: s.speechConfigured,
            pendingApprovalCommand: s.pendingApprovalCommand,
            pendingApprovalInteractionId: s.pendingApprovalInteractionId,
            pendingApprovalToolName: s.pendingApprovalToolName,
            pendingApprovalSubagentLabel: s.pendingApprovalSubagentLabel,
            activePendingInteractionCount: s.activePendingInteractionCount,
            activePendingInteractionIndex: s.activePendingInteractionIndex,
            activeQuestion: s.activeQuestion,
            activeCordisRequest: s.activeCordisRequest,
            contextPctHigh: s.contextPct >= 80 ? s.contextPct : 0,
            pendingAttachments: s.pendingAttachments,
            queuedMessages: s.queuedMessages,
            activeWorkspace: s.activeWorkspaceDisplayName,
            isEmptyChat: s.isEmptyChat,
            isTemporaryChat: s.isTemporaryChat,
            hasTurns: s.turns.isNotEmpty,
            hasMultiTurns: s.turns.length >= 2,
            isStreaming: s.isStreaming,
            isStopping: s.isStopping,
            isCompactingContext: s.isCompactingContext,
            isTtsSpeaking: s.isTtsSpeaking,
            allowedCommandPrefixCount: s.sessionAllowedCommandPrefixes.length,
            canCycleEffort: model != null && model.efforts.length >= 2,
            enterToSend: s.enterToSend,
            busyEnterMode: s.busyEnterMode,
            activeModelId: s.activeModelId,
            modelShort: s.modelShort,
            modelEffort: s.modelEffort,
            activeEffortDepth: () {
              if (model == null || model.efforts.isEmpty) return -1;
              final curId = (s.modelEffortId.isNotEmpty
                      ? s.modelEffortId
                      : model.defaultEffort)
                  .trim()
                  .toLowerCase();
              final matched = model.efforts
                  .where((e) =>
                      e.id.trim().toLowerCase() == curId ||
                      (curId.isEmpty && e.zhLabel == s.modelEffort))
                  .firstOrNull;
              return matched?.depthLevel ?? 2;
            }(),
            hasAvailableModels: s.hasAvailableModels,
            fallbackModelShort: model?.shortLabel ?? '',
            fallbackModelEffort: model != null
                ? (s.modelEffort.isNotEmpty
                    ? s.modelEffort
                    : (model.efforts
                            .where((e) => e.id == model.defaultEffort)
                            .firstOrNull
                            ?.zhLabel ??
                        ''))
                : '',
            connectionPhase: s.connectionPhase,
            isDshConnected: s.isDshConnected,
            hydratingDomains: s.hydratingDomains,
            hostIsLocal: host.isLocal,
            hostDirectMode: host.directMode,
            hostNeedsAuth: host.needsAuth,
            routableProvidersCount: s.routableProviders.length,
            offlineUnsentNotice: s.offlineUnsentNotice,
          );
        },
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = state.activePermission;
    final hasText = _hasText || state.pendingAttachments.isNotEmpty;
    final showApproval = state.pendingApprovalCommand != null;
    final showQuestion = !showApproval && state.activeQuestion != null;
    final showCordis = !showApproval && !showQuestion && state.activeCordisRequest != null;
    final hasTakeover = showApproval || showQuestion || showCordis;
    final activeTakeoverKey = showApproval
        ? 'a:${state.pendingApprovalInteractionId ?? state.pendingApprovalCommand.hashCode}'
        : (showQuestion
            ? 'q:${state.activeQuestion!.interactionId}'
            : (showCordis ? 'c:${state.activeCordisRequest!.interactionId}' : null));
    if (activeTakeoverKey != _lastTakeoverKey) {
      _lastTakeoverKey = activeTakeoverKey;
      _takeoverCollapsed = false;
    }
    if (state.activePendingInteractionCount == 0 && _questionDraftsByInteractionId.isNotEmpty) {
      _questionDraftsByInteractionId.clear();
    }
    final showExpandedTakeover = hasTakeover && !_takeoverCollapsed;
    if (_streamModeDeckOpen && (!state.isStreaming || !hasText || showExpandedTakeover || _plusOpen)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _streamModeDeckOpen) {
          setState(() => _streamModeDeckOpen = false);
          if (_mentionTrigger == null) _syncSuggestionsNotifier(false);
        }
      });
    }
    final showRiskPill = perm.risky && !showExpandedTakeover && !state.isEmptyChat && !_plusOpen;
    final showReadOnlyPill =
        perm.id == 'read-only' && !showExpandedTakeover && !state.isEmptyChat && !_plusOpen;
    final showPlanPill = state.planMode && !showExpandedTakeover && !_plusOpen;
    final showTtsPill = state.isTtsSpeaking && !showExpandedTakeover && !_plusOpen;
    final showAllowedPrefixesPill = state.allowedCommandPrefixCount > 0 &&
        !showExpandedTakeover &&
        !state.isEmptyChat &&
        !_plusOpen;
    final showCompactNudgePill = state.contextPctHigh >= 80 &&
        !_compactNudgeDismissed &&
        !state.isStreaming &&
        !state.isEmptyChat &&
        !showExpandedTakeover &&
        !_plusOpen;
    if (state.contextPctHigh < 80 && _compactNudgeDismissed) {
      _compactNudgeDismissed = false;
    }
    final hasStatusPills = showRiskPill ||
        showReadOnlyPill ||
        showPlanPill ||
        showTtsPill ||
        showAllowedPrefixesPill ||
        showCompactNudgePill ||
        state.isCompactingContext;
    final screenW = MediaQuery.sizeOf(context).width;
    final isWide = screenW >= 540;

    if (showExpandedTakeover &&
        (_plusOpen || _streamModeDeckOpen || _mentionTrigger != null || widget.focusNode.hasFocus)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (widget.focusNode.hasFocus) {
          widget.focusNode.unfocus();
        }
        if (_plusOpen) _setPlusOpen(false);
        if (_streamModeDeckOpen) {
          setState(() => _streamModeDeckOpen = false);
        }
        if (_mentionTrigger != null) {
          setState(() {
            _mentionTrigger = null;
            _mentionQuery = '';
          });
          _activeSuggestionIdxNotifier.value = 0;
          _syncSuggestionsNotifier(false);
        }
      });
    }
    final showSuggestions = !showExpandedTakeover &&
        !_plusOpen &&
        !_streamModeDeckOpen &&
        (_mentionTrigger == '/' || _mentionTrigger == '@');
    if (!showSuggestions) {
      _latestCommands = const [];
      _latestRefs = const [];
      if (!_streamModeDeckOpen && widget.suggestionsOpenNotifier?.value == true) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_streamModeDeckOpen) _syncSuggestionsNotifier(false);
        });
      }
    }
    final isHostNeedsAuth = !state.hostIsLocal &&
        (state.hostNeedsAuth || state.connectionPhase == ConnectionPhase.needsAuth);
    final isHostConnecting = state.connectionPhase == ConnectionPhase.connecting ||
        state.connectionPhase == ConnectionPhase.reconnecting ||
        state.connectionPhase == ConnectionPhase.bootstrapping;
    final isHostConnected = state.isDshConnected &&
        state.connectionPhase == ConnectionPhase.connected;
    final hasCachedModelWhileReconnecting =
        state.connectionPhase == ConnectionPhase.reconnecting && state.hasAvailableModels;
    final isHydratingModels =
        isHostConnected && state.hydratingDomains && !state.hasAvailableModels;
    final needsModelConfig = isHostConnected &&
        !state.hydratingDomains &&
        !state.hasAvailableModels &&
        state.routableProvidersCount == 0;

    final isDesktopPlatform = _isDesktopPlatform;

    Widget buildScrollDroplet(
      bool showDroplet, {
      bool hasNewBelow = false,
      bool inlineWithPills = false,
    }) {
      final visible = showDroplet &&
          !state.isEmptyChat &&
          !_plusOpen &&
          !_streamModeDeckOpen &&
          !showExpandedTakeover &&
          !showSuggestions;
      final size = inlineWithPills ? 36.0 : 44.0;
      final showActivityPill = state.isStreaming || hasNewBelow;
      final pillLabel = state.isStreaming ? '正在回复' : '有新回复';
      final morphDur = GrassBagMotion.duration(context, const Duration(milliseconds: 220));
      final dropletButton = GrassBagGlassPillButton(
        tier: state.glassTier,
        useOwnLayer: !inlineWithPills,
        height: showActivityPill ? (inlineWithPills ? 36 : 40) : size,
        padding: EdgeInsets.symmetric(
          horizontal: showActivityPill ? 12.5 : (inlineWithPills ? 9.5 : 12.5),
        ),
        onTap: () => widget.onScrollToBottom?.call(),
        child: AnimatedSize(
          duration: morphDur,
          curve: Curves.easeOutCubic,
          alignment: Alignment.centerRight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showActivityPill) ...[
                GrassBagStatusDot(
                  color: t.primary,
                  pulsing: state.isStreaming,
                  size: 7,
                ),
                const SizedBox(width: 6),
                Text(
                  pillLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.primary,
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Icon(
                CupertinoIcons.chevron_down,
                size: showActivityPill
                    ? 13.5
                    : (inlineWithPills ? 17 : 19),
                color: showActivityPill ? t.primary : t.text,
              ),
            ],
          ),
        ),
      );
      return AnimatedSwitcher(
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 210)),
        reverseDuration: GrassBagMotion.duration(context, const Duration(milliseconds: 150)),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        // Genuine Liquid Glass materialize + float-in (ZERO OpacityLayer over BackdropFilter!).
        transitionBuilder: (child, anim) {
          return SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.22),
              end: Offset.zero,
            ).animate(anim),
            child: GrassBagMaterializeTransition(
              animation: anim,
              tier: state.glassTier,
              scaleFrom: 0.86,
              alignment: Alignment.bottomRight,
              child: child,
            ),
          );
        },
        child: visible
            ? Padding(
                key: const ValueKey('scroll-down-droplet'),
                padding: inlineWithPills
                    ? const EdgeInsets.only(left: 8)
                    : const EdgeInsets.only(bottom: 10),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: inlineWithPills
                      ? Tooltip(
                          message: showActivityPill ? '回到底部查看最新回复' : '回到底部',
                          child: dropletButton,
                        )
                      : GlassBackdropGroup(
                          enabled: false,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.onJumpPreviousTurn != null && state.hasTurns) ...[
                                () {
                                  final prevBtn = GrassBagGlassCircleButton(
                                    key: const ValueKey('scroll-prev-turn-droplet'),
                                    icon: CupertinoIcons.chevron_up,
                                    iconSize: 17.5,
                                    size: showActivityPill ? 40 : 42,
                                    useOwnLayer: true,
                                    tooltip: state.hasMultiTurns
                                        ? '回到本轮/上一轮提问 · 长按打开大纲'
                                        : '回到本轮开头',
                                    tier: state.glassTier,
                                    onTap: widget.onJumpPreviousTurn!,
                                  );
                                  if (widget.onOpenTurnOutline == null) return prevBtn;
                                  return GrassBagGlassLongPressTrigger(
                                    tier: state.glassTier,
                                    isCircle: true,
                                    menuBuilder: (_) => GrassBagLongPressMenuSpec(
                                      menuWidth: 224.0,
                                      preferAbove: true,
                                      items: [
                                        GrassBagContextMenuItem(
                                          label: '提问大纲',
                                          subtitle: '查看全部轮次并快速定位',
                                          icon: CupertinoIcons.list_number,
                                          onTap: widget.onOpenTurnOutline!,
                                        ),
                                        GrassBagContextMenuItem(
                                          label: '收起全部思考与过程',
                                          subtitle: '一键折叠已展开的思考和工具卡片',
                                          icon: CupertinoIcons.chevron_compact_up,
                                          onTap: () {
                                            ctrl.collapseAllTurnProcesses();
                                            ctrl.showToast('已收起全部思考与过程', tone: ToastTone.ok);
                                          },
                                        ),
                                      ],
                                    ),
                                    liftedBuilder: (_) => GrassBagGlassCircleButton(
                                      icon: CupertinoIcons.chevron_up,
                                      iconSize: 17.5,
                                      size: showActivityPill ? 40 : 42,
                                      useOwnLayer: true,
                                      tier: state.glassTier,
                                      onTap: () {},
                                    ),
                                    child: prevBtn,
                                  );
                                }(),
                                const SizedBox(width: 8),
                              ],
                              Tooltip(
                                message: showActivityPill ? '回到底部查看最新回复' : '回到底部',
                                child: dropletButton,
                              ),
                            ],
                          ),
                        ),
                ),
              )
            : const SizedBox.shrink(key: ValueKey('scroll-down-empty')),
      );
    }

    Widget scrollDropletWidget({bool inlineWithPills = false}) {
      final showListen = widget.showScrollToBottomListenable;
      final newListen = widget.hasNewBelowListenable;
      if (showListen != null && newListen != null) {
        return ListenableBuilder(
          listenable: Listenable.merge([showListen, newListen]),
          builder: (_, __) => buildScrollDroplet(
            showListen.value,
            hasNewBelow: newListen.value,
            inlineWithPills: inlineWithPills,
          ),
        );
      }
      if (showListen != null) {
        return ValueListenableBuilder<bool>(
          valueListenable: showListen,
          builder: (_, visible, __) =>
              buildScrollDroplet(visible, inlineWithPills: inlineWithPills),
        );
      }
      return buildScrollDroplet(
        widget.showScrollToBottom,
        hasNewBelow: newListen?.value ?? false,
        inlineWithPills: inlineWithPills,
      );
    }

    return Center(
      heightFactor: 1.0,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: LayoutBuilder(
          builder: (context, dockBox) {
            final maxDockH = dockBox.maxHeight.isFinite ? dockBox.maxHeight : 560.0;
            final hasComposerAccessories = state.pendingAttachments.isNotEmpty ||
                _pickedReferences.isNotEmpty ||
                _activeQuote != null ||
                state.queuedMessages.isNotEmpty ||
                widget.editingContextNotifier?.value != null;
            final isTightDock = dockBox.maxHeight.isFinite &&
                (maxDockH < 290.0 || (maxDockH < 430.0 && hasComposerAccessories));
            final overlayOpen = showSuggestions || _plusOpen || _streamModeDeckOpen;
            final effectiveTextMaxLines = (overlayOpen && maxDockH < 260.0)
                ? 1
                : (maxDockH < 210.0
                    ? 2
                    : (maxDockH < 270.0 || (hasComposerAccessories && maxDockH < 420.0)
                        ? 3
                        : (isDesktopPlatform && maxDockH >= 480.0 ? 10 : 6)));
            final suggestionListMaxH =
                math.min(220.0, math.max(84.0, maxDockH - (hasStatusPills ? 196.0 : 156.0)));
            // On compact phones with IME open (< 300dp dock height), fold "收起查看对话" inside
            // the takeover header so the card gains +44dp for options & input instead of crushing!
            final compactTakeover = showExpandedTakeover && maxDockH < 300.0;
            final collapseBarH = (showExpandedTakeover && !compactTakeover) ? 44.0 : 0.0;
            final takeoverMaxH = math.min(
              560.0,
              math.max(140.0, maxDockH - (hasStatusPills ? 48.0 : 0.0) - collapseBarH),
            );
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Keep floating "Scroll to latest" droplet OUTSIDE _ComposerHeightReporter when no
                // status pills row is active; when status pills ARE active it shares their row inline!
                if (!hasStatusPills && maxDockH >= 140.0) scrollDropletWidget(),

                // Single Flexible + single AnimatedSwitcher slot shared by `/`/`@` suggestions,
                // the `+` Deck, and the Steer/Queue Deck (strictly mutually exclusive!) so
                // switching overlays NEVER stacks two full-width refractive glass panels!
                Flexible(
                  fit: FlexFit.loose,
                  child: AnimatedSwitcher(
                    duration: GrassBagMotion.duration(context, const Duration(milliseconds: 200)),
                    reverseDuration:
                        GrassBagMotion.duration(context, const Duration(milliseconds: 140)),
                    switchInCurve: Curves.linear,
                    switchOutCurve: Curves.linear,
                    layoutBuilder: (currentChild, previousChildren) => Stack(
                      alignment: Alignment.bottomCenter,
                      clipBehavior: Clip.none,
                      children: [
                        ...previousChildren,
                        if (currentChild != null) currentChild,
                      ],
                    ),
                    transitionBuilder: (child, anim) {
                      final keyVal = child.key is ValueKey<String>
                          ? (child.key as ValueKey<String>).value
                          : '';
                      final align = keyVal == 'plus-deck-open'
                          ? Alignment.bottomLeft
                          : (keyVal == 'stream-mode-deck-open'
                              ? Alignment.bottomRight
                              : Alignment.bottomCenter);
                      return _ComposerSlideMaterialize(
                        animation: anim,
                        tier: state.glassTier,
                        alignment: align,
                        beginOffset: const Offset(0, 0.05),
                        scaleFrom: 0.94,
                        contentSigma: 0.0,
                        child: child,
                      );
                    },
                    child: showSuggestions
                        ? Consumer(
                            key: const ValueKey('suggestions-box'),
                      builder: (context, leafRef, _) {
                        final leafSlashCommands = _mentionTrigger == '/'
                            ? leafRef.watch(appProvider.select((s) => s.slashCommands))
                            : const <SlashCommandItem>[];
                        final leafWorkspaceFiles = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.workspaceFiles))
                            : const <WorkspaceFileNode>[];
                        final leafWorkspaceDiffs = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.workspaceDiffs))
                            : const <WorkspaceDiffRecord>[];
                        final leafSessions = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.sessions))
                            : const <ChatSessionItem>[];
                        final leafActiveSessionId = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.activeSessionId))
                            : null;
                        final leafTurns = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.turns))
                            : const <NormalizedTurn>[];
                        return ValueListenableBuilder<int>(
                          valueListenable: _suggestionTickNotifier,
                          builder: (context, _, __) {
                            final filteredCommands = _mentionTrigger == '/'
                                ? ChatComposerDock.rankSlashCommands(
                                    leafSlashCommands,
                                    _mentionQuery,
                                  )
                                : const <SlashCommandItem>[];
                            final filteredRefs = _mentionTrigger == '@'
                                ? () {
                                    final seen = <String>{};
                                    final candidates =
                                        <({Map<String, String> item, int rank, int sectionOrder})>[];
                                    int rankFor(String path, String label) =>
                                        ChatComposerDock.scoreMentionCandidate(
                                          _mentionQuery,
                                          path,
                                          label,
                                        );
                                    // 1. Modified workspace files (0ms instant, highest Codex relevance!)
                                    for (final d in leafWorkspaceDiffs) {
                                      final p = d.path.trim();
                                      if (p.isEmpty) continue;
                                      final rank = rankFor(p, '');
                                      if (rank >= 0 && seen.add(p)) {
                                        final badge = d.summary == '新增'
                                            ? 'A +${d.added}'
                                            : (d.summary == '已删除'
                                                ? 'D -${d.removed}'
                                                : 'M +${d.added}');
                                        candidates.add((
                                          item: {
                                            'path': p,
                                            'kind': 'file',
                                            'section': 'modified',
                                            'diffBadge': badge,
                                          },
                                          rank: rank,
                                          sectionOrder: 0,
                                        ));
                                      }
                                    }
                                    // 1b. Recent conversation-touched files (deliverables, @refs, tool file paths)
                                    final recentTurnPaths = <String>[];
                                    for (var ti = leafTurns.length - 1;
                                        ti >= 0 && recentTurnPaths.length < 8;
                                        ti--) {
                                      final turn = leafTurns[ti];
                                      for (final deliv in turn.deliverables) {
                                        final dp = (deliv['path'] ?? '').toString().trim();
                                        if (dp.isNotEmpty &&
                                            !dp.startsWith('http') &&
                                            !recentTurnPaths.contains(dp)) {
                                          recentTurnPaths.add(dp);
                                        }
                                      }
                                      final uRefs = turn.userMessage?.references ?? const [];
                                      for (final r in uRefs) {
                                        if (r['kind'] == 'session') continue;
                                        final rp = _parseFileLineRange(
                                          (r['path'] ?? '').toString(),
                                        ).filePath;
                                        if (rp.isNotEmpty && !recentTurnPaths.contains(rp)) {
                                          recentTurnPaths.add(rp);
                                        }
                                      }
                                      for (final step in turn.steps) {
                                        if (step is ToolStep) {
                                          final hit = RegExp(
                                            r"""(?:^|[\s`'"(])([a-zA-Z0-9_./-]+\.[a-zA-Z0-9]{1,8})(?:$|[\s`'")\],:])""",
                                          ).firstMatch('${step.title} ${step.summary}');
                                          final fp = (hit?.group(1) ?? '').trim();
                                          if (fp.contains('/') &&
                                              !fp.startsWith('http') &&
                                              !recentTurnPaths.contains(fp)) {
                                            recentTurnPaths.add(fp);
                                          }
                                        }
                                      }
                                    }
                                    for (final p in recentTurnPaths) {
                                      final rank = rankFor(p, '');
                                      if (rank >= 0 && seen.add(p)) {
                                        candidates.add((
                                          item: {
                                            'path': p,
                                            'kind': 'file',
                                            'section': 'recent',
                                            'diffBadge': '近期',
                                          },
                                          rank: rank,
                                          sectionOrder: 0,
                                        ));
                                      }
                                    }
                                    // 2. Remote fetched refs (live server search)
                                    for (final r in _remoteRefs) {
                                      final p = r['path'] ?? '';
                                      final lbl = r['label'] ?? '';
                                      if (p.isEmpty) continue;
                                      final isSess = r['kind'] == 'session';
                                      if (isSess && p == 'session:$leafActiveSessionId') continue;
                                      final rank = rankFor(p, lbl);
                                      if (rank >= 0 && seen.add(p)) {
                                        candidates.add((
                                          item: {
                                            ...r,
                                            'section': isSess ? 'session' : 'file',
                                          },
                                          rank: rank,
                                          sectionOrder: isSess ? 2 : 1,
                                        ));
                                      }
                                    }
                                    // 3. 0ms cached workspace file index + mounted workspace tree
                                    for (final p in ctrl.getCachedMentionFilePaths()) {
                                      final rank = rankFor(p, '');
                                      if (rank >= 0 && seen.add(p)) {
                                        candidates.add((
                                          item: {'path': p, 'kind': 'file', 'section': 'file'},
                                          rank: rank,
                                          sectionOrder: 1,
                                        ));
                                      }
                                    }
                                    for (final p in _getFlattenedFilePaths(leafWorkspaceFiles)) {
                                      final rank = rankFor(p, '');
                                      if (rank >= 0 && seen.add(p)) {
                                        candidates.add((
                                          item: {'path': p, 'kind': 'file', 'section': 'file'},
                                          rank: rank,
                                          sectionOrder: 1,
                                        ));
                                      }
                                    }
                                    // 4. 0ms local recent sessions (so `@` always surfaces conversations!)
                                    var localSessAdded = 0;
                                    final cleanMentionQ =
                                        ChatComposerDock.splitMentionQueryAndLineAnchor(
                                          _mentionQuery,
                                        ).query;
                                    for (final s in leafSessions) {
                                      if (s.archived || s.id == leafActiveSessionId) continue;
                                      final p = 'session:${s.id}';
                                      final rank = rankFor(p, s.title);
                                      if (rank >= 0 && seen.add(p)) {
                                        candidates.add((
                                          item: {
                                            'path': p,
                                            'label': s.title,
                                            'kind': 'session',
                                            'section': 'session',
                                          },
                                          rank: rank,
                                          sectionOrder: 2,
                                        ));
                                        if (++localSessAdded >= 6 && cleanMentionQ.isEmpty) break;
                                      }
                                    }
                                    if (cleanMentionQ.isNotEmpty) {
                                      candidates.sort((a, b) {
                                        final byRank = a.rank.compareTo(b.rank);
                                        if (byRank != 0) return byRank;
                                        final bySec = a.sectionOrder.compareTo(b.sectionOrder);
                                        if (bySec != 0) return bySec;
                                        final ap = a.item['path'] ?? '';
                                        final bp = b.item['path'] ?? '';
                                        final aBase = ap.substring(ap.lastIndexOf('/') + 1);
                                        final bBase = bp.substring(bp.lastIndexOf('/') + 1);
                                        final byBaseLen = aBase.length.compareTo(bBase.length);
                                        if (byBaseLen != 0) return byBaseLen;
                                        return ap.length.compareTo(bp.length);
                                      });
                                    } else {
                                      candidates.sort(
                                        (a, b) => a.sectionOrder.compareTo(b.sectionOrder),
                                      );
                                    }
                                    return [
                                      for (var i = 0; i < candidates.length && i < 24; i++)
                                        candidates[i].item,
                                    ];
                                  }()
                                : const <Map<String, String>>[];
                            _latestCommands = filteredCommands;
                            _latestRefs = filteredRefs;
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: GlassBackdropGroup(
                                enabled: false,
                                child: GrassBagGlass(
                                  tier: state.glassTier,
                                  borderRadius: 22,
                                  elevated: true,
                                  interactiveGlow: false,
                                  useSheetSettings: true,
                                  clipBehavior: Clip.antiAlias,
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(8, 0, 2, 4),
                                        child: Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                _mentionTrigger == '/'
                                                    ? '快捷指令${filteredCommands.isNotEmpty ? ' (${filteredCommands.length})' : ''}'
                                                    : '引用文件与会话${filteredRefs.isNotEmpty ? ' (${filteredRefs.length})' : ''}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: t.text3,
                                                ),
                                              ),
                                            ),
                                            if (_mentionTrigger == '@' && _loadingRefs) ...[
                                              const SizedBox(width: 7),
                                              GrassBagActivityIndicator(radius: 5.5, color: t.primary),
                                            ],
                                            const SizedBox(width: 8),
                                            Tooltip(
                                              message: '关闭提示',
                                              excludeFromSemantics: true,
                                              child: Semantics(
                                                button: true,
                                                label: '关闭提示',
                                                child: GrassBagSpringTap(
                                                  onTap: _dismissSuggestions,
                                                  pressedScale: 0.88,
                                                  haptic: true,
                                                  child: SizedBox(
                                                    width: 40,
                                                    height: 40,
                                                    child: Center(
                                                      child: Icon(
                                                        CupertinoIcons.xmark,
                                                        size: 13.5,
                                                        color: t.text3,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      Flexible(
                                        fit: FlexFit.loose,
                                        child: AnimatedSize(
                                          duration: GrassBagMotion.duration(
                                            context,
                                            const Duration(milliseconds: 150),
                                            reduced: const Duration(milliseconds: 1),
                                          ),
                                          curve: Curves.easeOutCubic,
                                          alignment: Alignment.bottomCenter,
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(maxHeight: suggestionListMaxH),
                                            child: SingleChildScrollView(
                                              controller: _suggestionScrollCtrl,
                                              physics: const BouncingScrollPhysics(),
                                              child: ValueListenableBuilder<int>(
                                                valueListenable: _activeSuggestionIdxNotifier,
                                                builder: (_, activeSuggestionIdx, __) => Column(
                                                  mainAxisSize: MainAxisSize.min,
                                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                                  children: [
                                                    if (_mentionTrigger == '/' && filteredCommands.isEmpty)
                                                      Padding(
                                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                                        child: Text(
                                                          '未匹配到内置快捷指令，直接发送将交给 DSH 执行',
                                                          style: TextStyle(fontSize: 12, color: t.text3),
                                                        ),
                                                      )
                                                    else if (_mentionTrigger == '/')
                                                      for (var ci = 0; ci < filteredCommands.length; ci++)
                                                        () {
                                                          final cmd = filteredCommands[ci];
                                                          final active = (isDesktopPlatform || _keyboardNavigatingSuggestions) &&
                                                              ci ==
                                                                  activeSuggestionIdx.clamp(
                                                                    0,
                                                                    filteredCommands.length - 1,
                                                                  );
                                                          final isInstant = _isInstantSlashCommand(
                                                            cmd.command,
                                                            isEmptyChat: state.isEmptyChat,
                                                          );
                                                          final isSkill = cmd.command.startsWith('/skill:');
                                                          final subtitle = cmd.desc.trim().isEmpty
                                                              ? cmd.title
                                                              : (cmd.title.trim().isEmpty
                                                                  ? cmd.desc
                                                                  : '${cmd.title} · ${cmd.desc}');
                                                          return MouseRegion(
                                                            onEnter: (_) {
                                                              if (_activeSuggestionIdxNotifier.value != ci) {
                                                                _keyboardNavigatingSuggestions = true;
                                                                _activeSuggestionIdxNotifier.value = ci;
                                                              }
                                                            },
                                                            child: GrassBagSpringTap(
                                                              onTap: () => _applySuggestion(
                                                                cmd.command,
                                                                executeImmediately: isInstant,
                                                              ),
                                                              child: AnimatedContainer(
                                                                duration: GrassBagMotion.duration(
                                                                  context,
                                                                  const Duration(milliseconds: 110),
                                                                ),
                                                                curve: Curves.easeOutCubic,
                                                                constraints: const BoxConstraints(minHeight: 44),
                                                                alignment: Alignment.centerLeft,
                                                                decoration: ShapeDecoration(
                                                                  gradient: LinearGradient(
                                                                    begin: Alignment.topLeft,
                                                                    end: Alignment.bottomRight,
                                                                    colors: active
                                                                        ? [
                                                                            t.primary.withValues(alpha: t.isDark ? 0.24 : 0.14),
                                                                            t.primary.withValues(alpha: t.isDark ? 0.12 : 0.07),
                                                                          ]
                                                                        : const [Colors.transparent, Colors.transparent],
                                                                  ),
                                                                  shape: RoundedSuperellipseBorder(
                                                                    borderRadius: BorderRadius.circular(13),
                                                                    side: BorderSide(
                                                                      color: active
                                                                          ? t.primary.withValues(
                                                                              alpha: t.isDark ? 0.34 : 0.24)
                                                                          : Colors.transparent,
                                                                      width: 0.65,
                                                                    ),
                                                                  ),
                                                                ),
                                                                padding: const EdgeInsets.symmetric(
                                                                  horizontal: 8,
                                                                  vertical: 8,
                                                                ),
                                                                child: Row(
                                                                  children: [
                                                                    ConstrainedBox(
                                                                      constraints: const BoxConstraints(maxWidth: 168),
                                                                      child: Container(
                                                                        padding: const EdgeInsets.symmetric(
                                                                          horizontal: 7,
                                                                          vertical: 2,
                                                                        ),
                                                                        decoration: ShapeDecoration(
                                                                          color: isSkill ? t.okSoft : t.primarySoft,
                                                                          shape: RoundedSuperellipseBorder(
                                                                            borderRadius: BorderRadius.circular(8),
                                                                            side: BorderSide(
                                                                              color: (isSkill ? t.ok : t.primary)
                                                                                  .withValues(alpha: t.isDark ? 0.30 : 0.20),
                                                                              width: 0.55,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                        child: Text(
                                                                          cmd.command,
                                                                          maxLines: 1,
                                                                          overflow: TextOverflow.ellipsis,
                                                                          style: TextStyle(
                                                                            fontFamily: 'monospace',
                                                                            fontSize: 12,
                                                                            fontWeight: FontWeight.w600,
                                                                            color: isSkill ? t.ok : t.primary,
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ),
                                                                    const SizedBox(width: 9),
                                                                    Expanded(
                                                                      child: Text(
                                                                        subtitle,
                                                                        maxLines: 1,
                                                                        overflow: TextOverflow.ellipsis,
                                                                        style: TextStyle(fontSize: 12.5, color: t.text2),
                                                                      ),
                                                                    ),
                                                                    if (isInstant) ...[
                                                                      const SizedBox(width: 6),
                                                                      GrassBagFresnelGlassSurface(
                                                                        isPill: true,
                                                                        innerWell: true,
                                                                        padding: const EdgeInsets.symmetric(
                                                                          horizontal: 6.5,
                                                                          vertical: 2,
                                                                        ),
                                                                        child: Text(
                                                                          '直达',
                                                                          style: TextStyle(
                                                                            fontSize: 10,
                                                                            fontWeight: FontWeight.w600,
                                                                            color: t.text3,
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ],
                                                                ),
                                                              ),
                                                            ),
                                                          );
                                                        }()
                                                    else if (filteredRefs.isEmpty)
                                                      Padding(
                                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                                        child: Row(
                                                          children: [
                                                            if (_loadingRefs) ...[
                                                              GrassBagActivityIndicator(radius: 6.5, color: t.primary),
                                                              const SizedBox(width: 8),
                                                              Text(
                                                                '正在搜索工作区文件与引用…',
                                                                style: TextStyle(fontSize: 12, color: t.text3),
                                                              ),
                                                            ] else ...[
                                                              Expanded(
                                                                child: Text(
                                                                  !isHostConnected
                                                                      ? '当前未连接到主机，连接后可用 @ 引用工作区文件'
                                                                      : (state.activeWorkspace.isEmpty
                                                                          ? '暂未选择工作区，选择后可用 @ 引用文件'
                                                                          : '未找到匹配文件，可继续输入路径关键词'),
                                                                  style: TextStyle(fontSize: 12, color: t.text3),
                                                                ),
                                                              ),
                                                              if (!isHostConnected) ...[
                                                                const SizedBox(width: 8),
                                                                GrassBagSpringTap(
                                                                  onTap: () {
                                                                    _dismissSuggestions();
                                                                    if (widget.onOpenHostSettings != null) {
                                                                      widget.onOpenHostSettings!();
                                                                    } else {
                                                                      showHostQuickSheet(context, ref);
                                                                    }
                                                                  },
                                                                  child: GrassBagFresnelGlassSurface(
                                                                    isPill: true,
                                                                    innerWell: true,
                                                                    tintColor: t.primarySoft,
                                                                    padding: const EdgeInsets.symmetric(
                                                                      horizontal: 9,
                                                                      vertical: 4,
                                                                    ),
                                                                    child: Text(
                                                                      '连接主机',
                                                                      style: TextStyle(
                                                                        fontSize: 11.5,
                                                                        fontWeight: FontWeight.w600,
                                                                        color: t.primary,
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ),
                                                              ] else if (state.activeWorkspace.isEmpty) ...[
                                                                const SizedBox(width: 8),
                                                                GrassBagSpringTap(
                                                                  onTap: () {
                                                                    _dismissSuggestions();
                                                                    showWorkspaceSheet(context, ref);
                                                                  },
                                                                  child: GrassBagFresnelGlassSurface(
                                                                    isPill: true,
                                                                    innerWell: true,
                                                                    tintColor: t.primarySoft,
                                                                    padding: const EdgeInsets.symmetric(
                                                                      horizontal: 9,
                                                                      vertical: 4,
                                                                    ),
                                                                    child: Text(
                                                                      '选择工作区',
                                                                      style: TextStyle(
                                                                        fontSize: 11.5,
                                                                        fontWeight: FontWeight.w600,
                                                                        color: t.primary,
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ),
                                                              ],
                                                            ],
                                                          ],
                                                        ),
                                                      )
                                                    else
                                                      for (var ri = 0; ri < filteredRefs.length; ri++)
                                                        () {
                                                          final refItem = filteredRefs[ri];
                                                          final prevSection = ri > 0
                                                              ? filteredRefs[ri - 1]['section']
                                                              : null;
                                                          final curSection = refItem['section'];
                                                          final showSectionHeader =
                                                              _mentionQuery.isEmpty &&
                                                              curSection != null &&
                                                              curSection != prevSection;
                                                          final sectionTitle = switch (curSection) {
                                                            'modified' => '已修改文件',
                                                            'recent' => '近期提及',
                                                            'session' => '历史对话',
                                                            _ => '工作区文件',
                                                          };
                                                          final active = (isDesktopPlatform || _keyboardNavigatingSuggestions) &&
                                                              ri ==
                                                                  activeSuggestionIdx.clamp(
                                                                    0,
                                                                    filteredRefs.length - 1,
                                                                  );
                                                          final isSess = refItem['kind'] == 'session';
                                                          final rawPath = refItem['path'] ?? '';
                                                          final rawLabel = refItem['label'] ?? '';
                                                          final diffBadge = refItem['diffBadge'] ?? '';
                                                          final lastSlash = rawPath.lastIndexOf('/');
                                                          final primaryText = isSess
                                                              ? (rawLabel.isNotEmpty ? rawLabel : rawPath)
                                                              : (lastSlash >= 0
                                                                  ? rawPath.substring(lastSlash + 1)
                                                                  : rawPath);
                                                          final secondaryText = isSess
                                                              ? (rawLabel.isNotEmpty ? rawPath : '')
                                                              : (lastSlash > 0
                                                                  ? rawPath.substring(0, lastSlash)
                                                                  : '');
                                                          final q = ChatComposerDock
                                                              .splitMentionQueryAndLineAnchor(
                                                                _mentionQuery,
                                                              )
                                                              .query
                                                              .trim()
                                                              .toLowerCase();
                                                          final basePrimaryStyle = TextStyle(
                                                            fontFamily: isSess ? null : 'monospace',
                                                            fontSize: 12.5,
                                                            fontWeight: FontWeight.w600,
                                                            color: t.text,
                                                          );
                                                          Widget buildPrimaryLabel() {
                                                            if (q.isEmpty) {
                                                              return Text(
                                                                primaryText,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: basePrimaryStyle,
                                                              );
                                                            }
                                                            final low = primaryText.toLowerCase();
                                                            final hit = low.indexOf(q);
                                                            if (hit < 0) {
                                                              return Text(
                                                                primaryText,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: basePrimaryStyle,
                                                              );
                                                            }
                                                            return Text.rich(
                                                              TextSpan(
                                                                style: basePrimaryStyle,
                                                                children: [
                                                                  if (hit > 0)
                                                                    TextSpan(
                                                                      text: primaryText.substring(0, hit),
                                                                    ),
                                                                  TextSpan(
                                                                    text: primaryText.substring(
                                                                      hit,
                                                                      hit + q.length,
                                                                    ),
                                                                    style: basePrimaryStyle.copyWith(
                                                                      fontWeight: FontWeight.w800,
                                                                      color: isSess ? t.dusk : t.primary,
                                                                    ),
                                                                  ),
                                                                  if (hit + q.length < primaryText.length)
                                                                    TextSpan(
                                                                      text: primaryText.substring(
                                                                        hit + q.length,
                                                                      ),
                                                                    ),
                                                                ],
                                                              ),
                                                              maxLines: 1,
                                                              overflow: TextOverflow.ellipsis,
                                                            );
                                                          }
                                                          final rowWidget = MouseRegion(
                                                            onEnter: (_) {
                                                              if (_activeSuggestionIdxNotifier.value != ri) {
                                                                _keyboardNavigatingSuggestions = true;
                                                                _activeSuggestionIdxNotifier.value = ri;
                                                              }
                                                            },
                                                            child: GrassBagSpringTap(
                                                              onTap: () => _applySuggestion(
                                                                rawPath,
                                                                refItem: refItem,
                                                              ),
                                                              child: AnimatedContainer(
                                                                duration: GrassBagMotion.duration(
                                                                  context,
                                                                  const Duration(milliseconds: 110),
                                                                ),
                                                                curve: Curves.easeOutCubic,
                                                                constraints: const BoxConstraints(minHeight: 42),
                                                                alignment: Alignment.centerLeft,
                                                                decoration: ShapeDecoration(
                                                                  gradient: LinearGradient(
                                                                    begin: Alignment.topLeft,
                                                                    end: Alignment.bottomRight,
                                                                    colors: active
                                                                        ? [
                                                                            t.primary.withValues(alpha: t.isDark ? 0.24 : 0.14),
                                                                            t.primary.withValues(alpha: t.isDark ? 0.12 : 0.07),
                                                                          ]
                                                                        : const [Colors.transparent, Colors.transparent],
                                                                  ),
                                                                  shape: RoundedSuperellipseBorder(
                                                                    borderRadius: BorderRadius.circular(13),
                                                                    side: BorderSide(
                                                                      color: active
                                                                          ? t.primary.withValues(
                                                                              alpha: t.isDark ? 0.34 : 0.24)
                                                                          : Colors.transparent,
                                                                      width: 0.65,
                                                                    ),
                                                                  ),
                                                                ),
                                                                padding: const EdgeInsets.symmetric(
                                                                  horizontal: 8,
                                                                  vertical: 6.5,
                                                                ),
                                                                child: Row(
                                                                  children: [
                                                                    Icon(
                                                                      isSess
                                                                          ? CupertinoIcons.chat_bubble_text_fill
                                                                          : previewFileIcon(rawPath),
                                                                      size: 14.5,
                                                                      color: isSess
                                                                          ? t.dusk
                                                                          : (diffBadge.isNotEmpty
                                                                              ? t.warn
                                                                              : t.primary),
                                                                    ),
                                                                    const SizedBox(width: 9),
                                                                    Expanded(
                                                                      child: Column(
                                                                        mainAxisSize: MainAxisSize.min,
                                                                        crossAxisAlignment: CrossAxisAlignment.start,
                                                                        children: [
                                                                          buildPrimaryLabel(),
                                                                          if (secondaryText.isNotEmpty)
                                                                            Text(
                                                                              secondaryText,
                                                                              maxLines: 1,
                                                                              overflow: TextOverflow.ellipsis,
                                                                              style: TextStyle(
                                                                                fontFamily: 'monospace',
                                                                                fontSize: 10.5,
                                                                                color: t.text3,
                                                                              ),
                                                                            ),
                                                                        ],
                                                                      ),
                                                                    ),
                                                                    if (diffBadge.isNotEmpty) ...[
                                                                      const SizedBox(width: 6),
                                                                      GrassBagFresnelGlassSurface(
                                                                        isPill: true,
                                                                        innerWell: true,
                                                                        tintColor: diffBadge.startsWith('A')
                                                                            ? t.okSoft
                                                                            : (diffBadge.startsWith('D')
                                                                                ? t.errSoft
                                                                                : t.warnSoft),
                                                                        padding: const EdgeInsets.symmetric(
                                                                          horizontal: 6,
                                                                          vertical: 2,
                                                                        ),
                                                                        child: Text(
                                                                          diffBadge,
                                                                          style: TextStyle(
                                                                            fontFamily: 'monospace',
                                                                            fontSize: 10,
                                                                            fontWeight: FontWeight.w700,
                                                                            color: diffBadge.startsWith('A')
                                                                                ? t.ok
                                                                                : (diffBadge.startsWith('D')
                                                                                    ? t.err
                                                                                    : t.warn),
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ],
                                                                ),
                                                              ),
                                                            ),
                                                          );
                                                          if (!showSectionHeader) return rowWidget;
                                                          return Column(
                                                            mainAxisSize: MainAxisSize.min,
                                                            crossAxisAlignment: CrossAxisAlignment.stretch,
                                                            children: [
                                                              Padding(
                                                                padding: EdgeInsets.fromLTRB(
                                                                  8,
                                                                  ri == 0 ? 2 : 7,
                                                                  8,
                                                                  3,
                                                                ),
                                                                child: Text(
                                                                  sectionTitle,
                                                                  style: TextStyle(
                                                                    fontSize: 10.5,
                                                                    fontWeight: FontWeight.w600,
                                                                    color: t.text3,
                                                                  ),
                                                                ),
                                                              ),
                                                              rowWidget,
                                                            ],
                                                          );
                                                        }(),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        );
                      },
                    )
                  : (_plusOpen && !showExpandedTakeover)
                      ? Align(
                          key: const ValueKey('plus-deck-open'),
                          alignment: Alignment.bottomLeft,
                          heightFactor: 1.0,
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: isWide ? 344.0 : double.infinity,
                              ),
                              child: GlassBackdropGroup(
                                enabled: false,
                                child: GrassBagGlass(
                                  tier: state.glassTier,
                                  borderRadius: 28,
                                  elevated: true,
                                  useSheetSettings: true,
                                  interactiveGlow: false,
                                  clipBehavior: Clip.antiAlias,
                                  child: SingleChildScrollView(
                                    primary: false,
                                    child: _PlusDeckContent(
                                      onClose: () => _setPlusOpen(false),
                                      onOpenTerminal: widget.onOpenTerminal,
                                      onOpenVoice: (state.speechConfigured ||
                                              GrassBagNativeBridge.instance.isAndroidNative)
                                          ? _openVoiceInput
                                          : null,
                                      onTriggerMention: () => _triggerQuickInsertToken('@'),
                                      onTriggerSlash: () => _triggerQuickInsertToken('/'),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        )
                      : (!showExpandedTakeover && _streamModeDeckOpen && state.isStreaming && hasText)
                          ? Align(
                              key: const ValueKey('stream-mode-deck-open'),
                              alignment: Alignment.bottomRight,
                              heightFactor: 1.0,
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 288),
                                  child: GlassBackdropGroup(
                                    enabled: false,
                                    child: GrassBagGlass(
                                      tier: state.glassTier,
                                      borderRadius: 24,
                                      elevated: true,
                                      useSheetSettings: true,
                                      interactiveGlow: false,
                                      clipBehavior: Clip.antiAlias,
                                      padding: const EdgeInsets.all(8),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          _StreamSendModeRow(
                                            icon: CupertinoIcons.arrow_turn_down_right,
                                            iconColor: t.primary,
                                            title: '插话引导',
                                            subtitle: '立即在当前步骤间隙注入并发送',
                                            isDefault: state.busyEnterMode == 'steer',
                                            onTap: () {
                                              _setStreamModeDeckOpen(false);
                                              unawaited(_submit(mode: 'steer'));
                                            },
                                          ),
                                          Divider(height: 0.5, indent: 44, endIndent: 8, color: t.sep),
                                          _StreamSendModeRow(
                                            icon: CupertinoIcons.text_append,
                                            iconColor: t.primary,
                                            title: '本轮后排队',
                                            subtitle: '加入本轮后队列，回复结束自动发送',
                                            isDefault: state.busyEnterMode != 'steer',
                                            onTap: () {
                                              _setStreamModeDeckOpen(false);
                                              unawaited(_submit(mode: 'queue'));
                                            },
                                          ),
                                          Divider(height: 0.5, indent: 44, endIndent: 8, color: t.sep),
                                          _StreamSendModeRow(
                                            icon: CupertinoIcons.stop_circle_fill,
                                            iconColor: t.err,
                                            title: '打断并改问',
                                            subtitle: state.queuedMessages.isNotEmpty
                                                ? '停止当前回复并发送本条（将清空 ${state.queuedMessages.length} 条待发）'
                                                : '立即停止当前回复并发送本条',
                                            destructive: true,
                                            onTap: () {
                                              _setStreamModeDeckOpen(false);
                                              unawaited(_submit(mode: 'interrupt'));
                                            },
                                          ),
                                          Divider(height: 0.5, indent: 8, endIndent: 8, color: t.sep),
                                          Padding(
                                            padding: const EdgeInsets.fromLTRB(10, 7, 8, 3),
                                            child: Row(
                                              children: [
                                                Text(
                                                  '默认发送',
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.w500,
                                                    color: t.text3,
                                                  ),
                                                ),
                                                const Spacer(),
                                                _BusyDefaultModeSwitch(
                                                  activeMode: state.busyEnterMode,
                                                  onSelect: (m) {
                                                    HapticFeedback.selectionClick();
                                                    unawaited(ctrl.setBusyEnterMode(m));
                                                  },
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : const SizedBox.shrink(key: ValueKey('composer-overlay-empty')),
                  ),
                ),

            // Persistent Bottom Dock measured as ONE unit (Goal/Todo strip + active mode pills + composer/takeover)
            // so ListView tail spacer, bottom progressive scrim, and toast anchor NEVER overlap chat text!
            _ComposerHeightReporter(
              onHeightChanged: (h) {
                final n = widget.composerHeightNotifier;
                if (n != null && (n.value - h).abs() > 1.0) {
                  n.value = h;
                }
              },
              child: () {
                final dockBody = Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Collapsible takeover bar: smoothly materializes & folds between expanded
                  // collapse action and minimized reminder pill!
                  AnimatedSize(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 210),
                      reduced: const Duration(milliseconds: 1),
                    ),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.bottomCenter,
                    child: GlassBackdropGroup(
                      enabled: false,
                      child: AnimatedSwitcher(
                      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 190)),
                      reverseDuration:
                          GrassBagMotion.duration(context, const Duration(milliseconds: 140)),
                      switchInCurve: Curves.linear,
                      switchOutCurve: Curves.linear,
                      transitionBuilder: (child, anim) => GrassBagMaterializeTransition(
                        animation: anim,
                        tier: state.glassTier,
                        alignment: Alignment.bottomCenter,
                        scaleFrom: 0.94,
                        contentSigma: 0.0,
                        child: child,
                      ),
                      child: (hasTakeover && !_takeoverCollapsed && !compactTakeover)
                          ? Padding(
                              key: const ValueKey('takeover-collapse-bar'),
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: GrassBagGlassPillButton(
                                  tier: state.glassTier,
                                  height: 34,
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                  onTap: () => setState(() {
                                    _pendingSlideDir = 0;
                                    _takeoverCollapsed = true;
                                  }),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(CupertinoIcons.chevron_down, size: 12.5, color: t.text2),
                                      const SizedBox(width: 5),
                                      Text(
                                        '收起查看对话',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: t.text2,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          : (hasTakeover && _takeoverCollapsed)
                              ? Padding(
                                  key: const ValueKey('takeover-expand-pill'),
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Center(
                                    child: GrassBagGlassPillButton(
                                      tier: state.glassTier,
                                      height: 40,
                                      prominent: false,
                                      padding: const EdgeInsets.symmetric(horizontal: 14),
                                      onTap: () => setState(() {
                                        _pendingSlideDir = 0;
                                        _takeoverCollapsed = false;
                                      }),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          GrassBagStatusDot(color: t.warn, pulsing: true, size: 7.5),
                                          const SizedBox(width: 7),
                                          Text(
                                            showApproval
                                                ? '待确认执行 · 点击展开处理'
                                                : (showQuestion
                                                    ? '助手在等待你回答 · 点击展开'
                                                    : '待确认扩展运行 · 点击展开'),
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w600,
                                              color: t.warn,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                          Icon(CupertinoIcons.chevron_up, size: 13, color: t.warn),
                                        ],
                                      ),
                                    ),
                                  ),
                                )
                              : const SizedBox.shrink(key: ValueKey('takeover-bar-empty')),
                    ),
                    ),
                  ),

                  // Docked live Goal & Todo status strip (materialized glass disclosure, isolated leaf Consumer!)
                  GrassBagSmoothDisclosure(
                    expanded: !_plusOpen && !showExpandedTakeover,
                    fade: false,
                    useMaterialize: true,
                    materializeTier: state.glassTier,
                    child: const _LiveGoalTodoStrip(),
                  ),

                  // Active Status Pills row (shares horizontal row with scroll-to-bottom droplet!)
                  AnimatedSize(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 220),
                      reduced: const Duration(milliseconds: 1),
                    ),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.bottomCenter,
                    clipBehavior: Clip.none,
                    child: hasStatusPills
                        ? Padding(
                            padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
                            child: GrassBagGlassBarLayer(
                              tier: state.glassTier,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Expanded(
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: MediaQuery.withClampedTextScaling(
                                        maxScaleFactor: 1.2,
                                        child: Wrap(
                                        spacing: 8,
                                        runSpacing: 6,
                                        crossAxisAlignment: WrapCrossAlignment.center,
                                        children: [
                                          if (showCompactNudgePill || state.isCompactingContext) ...[
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 11),
                                              onTap: () {
                                                // Open Context breakdown sheet instead of firing irreversible
                                                // LLM compaction directly beside a dismiss button!
                                                if (!state.isCompactingContext) {
                                                  if (_plusOpen) _setPlusOpen(false);
                                                  if (_streamModeDeckOpen) {
                                                    _setStreamModeDeckOpen(false);
                                                  }
                                                  showContextSheet(context, ref);
                                                }
                                              },
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (state.isCompactingContext)
                                                    GrassBagActivityIndicator(
                                                      radius: 6.5,
                                                      color: t.primary,
                                                    )
                                                  else
                                                    Icon(
                                                      CupertinoIcons.arrow_down_right_arrow_up_left,
                                                      size: 13,
                                                      color: state.contextPctHigh >= 90 ? t.err : t.warn,
                                                    ),
                                                  const SizedBox(width: 5),
                                                  Text(
                                                    state.isCompactingContext
                                                        ? '正在精简上下文…'
                                                        : '上下文 ${state.contextPctHigh}% · 精简',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      fontFeatures: const [FontFeature.tabularFigures()],
                                                      color: state.isCompactingContext
                                                          ? t.primary
                                                          : (state.contextPctHigh >= 90 ? t.err : t.warn),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            // Separate sibling dismiss orb so closing the nudge NEVER
                                            // accidentally triggers context compaction!
                                            if (!state.isCompactingContext)
                                              GrassBagGlassCircleButton(
                                                tier: state.glassTier,
                                                size: 34,
                                                iconSize: 12.5,
                                                icon: CupertinoIcons.xmark,
                                                iconColor: t.text2,
                                                tooltip: '忽略精简提醒',
                                                useOwnLayer: false,
                                                onTap: () => setState(() => _compactNudgeDismissed = true),
                                              ),
                                          ],
                                          if (showPlanPill) ...[
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 12),
                                              onTap: () {
                                                final canApproveNow =
                                                    state.planReadyProse.isNotEmpty;
                                                final parsedSteps = canApproveNow
                                                    ? ChatComposerDock.extractPlanSteps(
                                                        state.planReadyProse,
                                                      )
                                                    : const <String>[];
                                                showGrassBagSheet<void>(
                                                  context,
                                                  title: canApproveNow ? '审阅并批准计划' : '计划模式',
                                                  subtitle: canApproveNow
                                                      ? (parsedSteps.isNotEmpty
                                                          ? '可勾选本次要执行的步骤，或补充微调要求后开始执行'
                                                          : '确认方案无误或补充微调说明后，退出计划模式并执行')
                                                      : '当前为只规划不改动模式，助手输出完整方案后可在此审阅并执行',
                                                  icon: CupertinoIcons.list_bullet_indent,
                                                  preferredHeight: canApproveNow
                                                      ? (parsedSteps.isNotEmpty ? 460 : 300)
                                                      : 186,
                                                  bodyBuilder: (sheetCtx) =>
                                                      _InteractivePlanApprovalSheetBody(
                                                    canApproveNow: canApproveNow,
                                                    parsedSteps: parsedSteps,
                                                    tier: state.glassTier,
                                                    onApproveExecute: (executionPrompt) {
                                                      Navigator.of(sheetCtx).pop();
                                                      GrassBagHaptics.confirm();
                                                      unawaited(() async {
                                                        final ok =
                                                            await ctrl.setPlanMode(false);
                                                        if (!mounted) return;
                                                        if (!ok) {
                                                          ctrl.showToast(
                                                            '退出计划模式失败，未开始执行，请稍后重试',
                                                            tone: ToastTone.warn,
                                                          );
                                                          return;
                                                        }
                                                        await ctrl.sendPrompt(executionPrompt);
                                                      }());
                                                    },
                                                    onExitOnly: () {
                                                      Navigator.of(sheetCtx).pop();
                                                      unawaited(ctrl.setPlanMode(false));
                                                    },
                                                  ),
                                                );
                                              },
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(CupertinoIcons.list_bullet_indent,
                                                      size: 13.5, color: t.dusk),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    state.planReadyProse.isNotEmpty
                                                        ? '计划模式 · 批准并执行'
                                                        : '计划模式',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      color: t.dusk,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            GrassBagGlassCircleButton(
                                              tier: state.glassTier,
                                              size: 34,
                                              iconSize: 12,
                                              icon: CupertinoIcons.xmark,
                                              iconColor: t.dusk,
                                              tooltip: '退出计划模式',
                                              useOwnLayer: false,
                                              onTap: () => ctrl.setPlanMode(false),
                                            ),
                                          ],
                                          if (showRiskPill)
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 12),
                                              onTap: () => showPermissionSheet(context, ref),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(CupertinoIcons.exclamationmark_shield_fill,
                                                      size: 14, color: t.warn),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    perm.name,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      color: t.warn,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(CupertinoIcons.chevron_right, size: 12, color: t.warn),
                                                ],
                                              ),
                                            ),
                                          if (showTtsPill)
                                            GrassBagGlassPillButton(
                                              key: const ValueKey('composer-tts-speaking-pill'),
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 12),
                                              onTap: () => unawaited(ctrl.stopSpeakingTurn()),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  GrassBagStatusDot(
                                                    color: t.primary,
                                                    pulsing: true,
                                                    size: 7,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Icon(
                                                    CupertinoIcons.speaker_2_fill,
                                                    size: 13.5,
                                                    color: t.primary,
                                                  ),
                                                  const SizedBox(width: 5),
                                                  Text(
                                                    '正在朗读 · 停止',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      color: t.primary,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          if (showAllowedPrefixesPill)
                                            GrassBagGlassPillButton(
                                              key: const ValueKey('composer-allowed-prefixes-pill'),
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 11),
                                              onTap: () => _showAllowedCommandPrefixesSheet(context),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    CupertinoIcons.checkmark_shield_fill,
                                                    size: 13.5,
                                                    color: t.ok,
                                                  ),
                                                  const SizedBox(width: 5),
                                                  Text(
                                                    '已放行 ${state.allowedCommandPrefixCount} 项命令',
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      fontFeatures: const [
                                                        FontFeature.tabularFigures(),
                                                      ],
                                                      color: t.ok,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          if (showReadOnlyPill)
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.symmetric(horizontal: 12),
                                              onTap: () => showPermissionSheet(context, ref),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(CupertinoIcons.lock_shield_fill,
                                                      size: 13.5, color: t.text2),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    perm.name,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      fontWeight: FontWeight.w600,
                                                      color: t.text2,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(CupertinoIcons.chevron_right, size: 12, color: t.text3),
                                                ],
                                              ),
                                            ),
                                        ],
                                      ),
                                      ),
                                    ),
                                  ),
                                  if (maxDockH >= 140.0) scrollDropletWidget(inlineWithPills: true),
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),

                  // Smooth height + Liquid Glass transition between Approval/Question/Cordis
                  // Takeover Cards & Floating Composer (genuine liquid_glass_widgets iOS 27 glass).
                  AnimatedSize(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 230),
                      reduced: const Duration(milliseconds: 1),
                    ),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.bottomCenter,
                    child: AnimatedSwitcher(
                duration: GrassBagMotion.duration(context, const Duration(milliseconds: 210)),
                switchInCurve: Curves.linear,
                switchOutCurve: Curves.linear,
                layoutBuilder: (currentChild, previousChildren) {
                  final curKey = currentChild?.key;
                  return Stack(
                    alignment: Alignment.bottomCenter,
                    children: [
                      for (final prev in previousChildren)
                        if (prev.key != curKey) prev,
                      if (currentChild != null) currentChild,
                    ],
                  );
                },
                transitionBuilder: (child, anim) => _ComposerSlideMaterialize(
                  animation: anim,
                  tier: state.glassTier,
                  beginOffset: _pendingSlideDir != 0
                      ? Offset(_pendingSlideDir > 0 ? 0.08 : -0.08, 0.0)
                      : const Offset(0, 0.05),
                  scaleFrom: _pendingSlideDir != 0 ? 0.98 : 0.96,
                  contentSigma: 4.5,
                  child: child,
                ),
                child: (showApproval && !_takeoverCollapsed)
                  ? _ApprovalTakeoverCard(
                      key: ValueKey(
                        'approval-${state.pendingApprovalInteractionId ?? 'none'}-${state.pendingApprovalCommand.hashCode}',
                      ),
                      command: state.pendingApprovalCommand!,
                      toolName: state.pendingApprovalToolName,
                      subagentLabel: state.pendingApprovalSubagentLabel,
                      approvablePrefix: GrassBagController.extractApprovableCommandPrefix(
                        state.pendingApprovalCommand,
                        state.pendingApprovalToolName,
                      ),
                      workspaceName: state.activeWorkspace,
                      isDirectMode: state.hostDirectMode,
                      pendingCount: state.activePendingInteractionCount,
                      pendingIndex: state.activePendingInteractionIndex,
                      onCyclePending: state.activePendingInteractionCount > 1
                          ? (delta) {
                              _pendingSlideDir = delta;
                              ctrl.cyclePendingInteraction(delta);
                            }
                          : null,
                      onCollapse: compactTakeover
                          ? () => setState(() {
                                _pendingSlideDir = 0;
                                _takeoverCollapsed = true;
                              })
                          : null,
                      maxHeight: takeoverMaxH,
                      tier: state.glassTier,
                      onDecision: ctrl.resolveApproval,
                      onApprovePrefix: ctrl.approveWithCommandPrefix,
                      onDenyWithFeedback: ctrl.denyApprovalWithFeedback,
                    )
                  : (showQuestion && !_takeoverCollapsed)
                      ? _UserQuestionTakeoverCard(
                          key: ValueKey('question-${state.activeQuestion!.interactionId}'),
                          question: state.activeQuestion!,
                          pendingCount: state.activePendingInteractionCount,
                          pendingIndex: state.activePendingInteractionIndex,
                          onCyclePending: state.activePendingInteractionCount > 1
                              ? (delta) {
                                  _pendingSlideDir = delta;
                                  ctrl.cyclePendingInteraction(delta);
                                }
                              : null,
                          onCollapse: compactTakeover
                              ? () => setState(() {
                                    _pendingSlideDir = 0;
                                    _takeoverCollapsed = true;
                                  })
                              : null,
                          initialDraft:
                              _questionDraftsByInteractionId[state.activeQuestion!.interactionId],
                          onDraftChanged: (draft) {
                            _questionDraftsByInteractionId[state.activeQuestion!.interactionId] =
                                draft;
                          },
                          maxHeight: takeoverMaxH,
                          tier: state.glassTier,
                          onSubmit: (payload) async {
                            final qId = state.activeQuestion!.interactionId;
                            final ok = await ctrl.resolveUserQuestion(payload);
                            if (ok) _questionDraftsByInteractionId.remove(qId);
                            return ok;
                          },
                          onCancel: () async {
                            final qId = state.activeQuestion!.interactionId;
                            final ok = await ctrl.skipUserQuestion();
                            if (ok) _questionDraftsByInteractionId.remove(qId);
                            return ok;
                          },
                        )
                      : (showCordis && !_takeoverCollapsed)
                          ? _CordisRunTakeoverCard(
                              key: ValueKey('cordis-${state.activeCordisRequest!.interactionId}'),
                              request: state.activeCordisRequest!,
                              pendingCount: state.activePendingInteractionCount,
                              pendingIndex: state.activePendingInteractionIndex,
                              onCyclePending: state.activePendingInteractionCount > 1
                                  ? (delta) {
                                      _pendingSlideDir = delta;
                                      ctrl.cyclePendingInteraction(delta);
                                    }
                                  : null,
                              onCollapse: compactTakeover
                                  ? () => setState(() {
                                        _pendingSlideDir = 0;
                                        _takeoverCollapsed = true;
                                      })
                                  : null,
                              maxHeight: takeoverMaxH,
                              tier: state.glassTier,
                              onDecision: ctrl.resolveCordisRun,
                            )
                          : GlassBackdropGroup(
                              key: const ValueKey('composer-pill-group'),
                              enabled: true,
                              joinEnclosing: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.translucent,
                                onVerticalDragStart: (_) {
                                  _composerSwipeDownAccum = 0.0;
                                  _composerDragY.value = 0.0;
                                },
                                onVerticalDragUpdate: (d) {
                                  final atInputTop =
                                      !_inputScrollCtrl.hasClients || _inputScrollCtrl.offset <= 2.0;
                                  if (d.delta.dy > 0 && atInputTop) {
                                    _composerSwipeDownAccum += d.delta.dy;
                                    _composerDragY.value =
                                        10.0 * (1.0 - math.exp(-_composerSwipeDownAccum / 48.0));
                                  } else {
                                    _composerSwipeDownAccum = 0.0;
                                    if (_composerDragY.value != 0.0) _composerDragY.value = 0.0;
                                  }
                                },
                                onVerticalDragEnd: (d) {
                                  final vel = d.primaryVelocity ?? 0.0;
                                  final atInputTop =
                                      !_inputScrollCtrl.hasClients || _inputScrollCtrl.offset <= 2.0;
                                  if (atInputTop &&
                                      (_composerSwipeDownAccum > 36.0 || vel > 420.0)) {
                                    if (_plusOpen) {
                                      _setPlusOpen(false);
                                      GrassBagHaptics.selection();
                                    } else if (_streamModeDeckOpen) {
                                      _setStreamModeDeckOpen(false);
                                      GrassBagHaptics.selection();
                                    } else if (_mentionTrigger != null) {
                                      _dismissSuggestions();
                                      GrassBagHaptics.selection();
                                    } else if (widget.focusNode.hasFocus) {
                                      widget.focusNode.unfocus();
                                      GrassBagHaptics.selection();
                                    }
                                  }
                                  _composerSwipeDownAccum = 0.0;
                                  _composerDragY.value = 0.0;
                                },
                                onVerticalDragCancel: () {
                                  _composerSwipeDownAccum = 0.0;
                                  _composerDragY.value = 0.0;
                                },
                                child: ValueListenableBuilder<double>(
                                  valueListenable: _composerDragY,
                                  builder: (ctx, dragY, child) => TweenAnimationBuilder<double>(
                                    tween: Tween<double>(end: dragY),
                                    duration: dragY > 0.01
                                        ? Duration.zero
                                        : GrassBagMotion.duration(
                                            ctx,
                                            const Duration(milliseconds: 190),
                                          ),
                                    curve: Curves.easeOutCubic,
                                    child: child,
                                    builder: (_, dy, c) => Transform.translate(
                                      offset: Offset(0, dy),
                                      child: c,
                                    ),
                                  ),
                                  child: GrassBagGlass(
                                    key: const ValueKey('composer-pill'),
                                    tier: state.glassTier,
                                    borderRadius: 28,
                                    elevated: true,
                                    // True Kyant/iOS 27 premium refractive Liquid Glass on the hero
                                    // composer capsule (shares the shell's single Impeller backdrop read!):
                                    useCardQuality: false,
                                    interactiveGlow: true,
                                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                                    child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    GrassBagSmoothDisclosure(
                                      expanded:
                                          state.offlineUnsentNotice != null && !state.isDshConnected,
                                      duration: const Duration(milliseconds: 180),
                                      reverseDuration: const Duration(milliseconds: 140),
                                      child: state.offlineUnsentNotice == null
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              key: const ValueKey('composer-offline-unsent-strip'),
                                              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                      child: GrassBagFresnelGlassSurface(
                                        borderRadius: 18,
                                        innerWell: true,
                                        tintColor: t.warnSoft,
                                        padding: const EdgeInsets.fromLTRB(11, 5.5, 5, 5.5),
                                        child: Row(
                                          children: [
                                            Icon(
                                              CupertinoIcons.exclamationmark_circle_fill,
                                              size: 14,
                                              color: t.warn,
                                            ),
                                            const SizedBox(width: 7),
                                            Expanded(
                                              child: Text(
                                                state.offlineUnsentNotice!,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w500,
                                                  height: 1.3,
                                                  color: t.text,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            GrassBagSpringTap(
                                              key: const ValueKey('composer-offline-connect-btn'),
                                              enablePointerGlow: false,
                                              haptic: true,
                                              onTap: () {
                                                widget.focusNode.unfocus();
                                                if (widget.onOpenHostSettings != null) {
                                                  widget.onOpenHostSettings!();
                                                } else {
                                                  showHostQuickSheet(context, ref);
                                                }
                                              },
                                              child: GrassBagFresnelGlassSurface(
                                                isPill: true,
                                                innerWell: true,
                                                interactive: true,
                                                tintColor: t.primary.withValues(alpha: 0.90),
                                                padding: const EdgeInsets.symmetric(
                                                  horizontal: 10,
                                                  vertical: 5,
                                                ),
                                                child: Text(
                                                  '连接主机',
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: t.onPrimary,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 2),
                                            Tooltip(
                                              message: '收起未发送提示',
                                              excludeFromSemantics: true,
                                              child: Semantics(
                                                button: true,
                                                label: '收起未发送提示',
                                                child: GrassBagSpringTap(
                                                  haptic: true,
                                                  pressedScale: 0.88,
                                                  enablePointerGlow: false,
                                                  onTap: ctrl.dismissOfflineUnsentNotice,
                                                  child: SizedBox(
                                                    width: 28,
                                                    height: 28,
                                                    child: Center(
                                                      child: Icon(
                                                        CupertinoIcons.xmark,
                                                        size: 13.5,
                                                        color: t.text3,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    ),
                                  GrassBagSmoothDisclosure(
                                    expanded: _clearedDraftUndo != null,
                                    duration: const Duration(milliseconds: 180),
                                    reverseDuration: const Duration(milliseconds: 140),
                                    child: _clearedDraftUndo == null
                                        ? const SizedBox.shrink()
                                        : Padding(
                                            key: const ValueKey('composer-clear-undo-strip'),
                                            padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                            child: GrassBagFresnelGlassSurface(
                                              borderRadius: 14,
                                              innerWell: true,
                                              tintColor: t.fill2,
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 10,
                                                vertical: 5,
                                              ),
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    CupertinoIcons.arrow_uturn_left_circle_fill,
                                                    size: 14,
                                                    color: t.primary,
                                                  ),
                                                  const SizedBox(width: 7),
                                                  Expanded(
                                                    child: Text(
                                                      '已清空草稿',
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        fontWeight: FontWeight.w500,
                                                        color: t.text2,
                                                      ),
                                                    ),
                                                  ),
                                                  GrassBagSpringTap(
                                                    key: const ValueKey('composer-clear-undo-btn'),
                                                    enablePointerGlow: false,
                                                    haptic: true,
                                                    onTap: _restoreClearedDraft,
                                                    child: GrassBagFresnelGlassSurface(
                                                      isPill: true,
                                                      innerWell: true,
                                                      interactive: true,
                                                      tintColor: t.primarySoft,
                                                      padding: const EdgeInsets.symmetric(
                                                        horizontal: 10,
                                                        vertical: 4.5,
                                                      ),
                                                      child: Text(
                                                        '撤销恢复',
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          fontWeight: FontWeight.w600,
                                                          color: t.primary,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                  ),
                                  if (widget.editingContextNotifier != null)
                                    ValueListenableBuilder<EditingMessageContext?>(
                                      valueListenable: widget.editingContextNotifier!,
                                      builder: (_, editCtx, __) {
                                        return GrassBagSmoothDisclosure(
                                          expanded: editCtx != null,
                                          duration: const Duration(milliseconds: 180),
                                          reverseDuration: const Duration(milliseconds: 140),
                                          child: editCtx == null
                                              ? const SizedBox.shrink()
                                              : Padding(
                                                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                          child: GrassBagFresnelGlassSurface(
                                            borderRadius: 14,
                                            innerWell: true,
                                            tintColor: t.primarySoft,
                                            padding: const EdgeInsets.fromLTRB(10, 5, 4, 5),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  CupertinoIcons.pencil,
                                                  size: 13,
                                                  color: t.primary,
                                                ),
                                                const SizedBox(width: 6),
                                                Expanded(
                                                  child: Text(
                                                    '正在编辑：${editCtx.originalText.replaceAll('\n', ' ')}',
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      fontWeight: FontWeight.w500,
                                                      color: t.primary,
                                                    ),
                                                  ),
                                                ),
                                                if (state.isStreaming) ...[
                                                  const SizedBox(width: 6),
                                                  GrassBagFresnelGlassSurface(
                                                    isPill: true,
                                                    innerWell: true,
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 8.5,
                                                      vertical: 4,
                                                    ),
                                                    child: Text(
                                                      state.busyEnterMode == 'steer'
                                                          ? '生成中·插话'
                                                          : '生成中·排队',
                                                      style: TextStyle(
                                                        fontSize: 11.0,
                                                        fontWeight: FontWeight.w500,
                                                        color: t.text3,
                                                      ),
                                                    ),
                                                  ),
                                                ] else if (editCtx.canBranchOrRestart) ...[
                                                  const SizedBox(width: 6),
                                                  Tooltip(
                                                    message: _editBranchResend
                                                        ? '点击切换为在对话末尾重发'
                                                        : (editCtx.isFirstTurn
                                                            ? '点击切换为新建对话重发首条提问'
                                                            : '点击切换为从此处分叉新分支重发'),
                                                    child: GrassBagSpringTap(
                                                      key: const ValueKey('composer-edit-branch-toggle'),
                                                      enablePointerGlow: false,
                                                      haptic: true,
                                                      onTap: () => setState(
                                                        () => _editBranchResend = !_editBranchResend,
                                                      ),
                                                      child: GrassBagFresnelGlassSurface(
                                                        isPill: true,
                                                        innerWell: true,
                                                        interactive: true,
                                                        tintColor: _editBranchResend
                                                            ? t.primarySoft
                                                            : null,
                                                        padding: const EdgeInsets.symmetric(
                                                          horizontal: 8.5,
                                                          vertical: 4,
                                                        ),
                                                        child: Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Icon(
                                                              _editBranchResend
                                                                  ? (editCtx.isFirstTurn
                                                                      ? CupertinoIcons.square_pencil
                                                                      : CupertinoIcons.arrow_branch)
                                                                  : CupertinoIcons.arrow_down_to_line,
                                                              size: 10.5,
                                                              color: _editBranchResend
                                                                  ? t.primary
                                                                  : t.text2,
                                                            ),
                                                            const SizedBox(width: 3.5),
                                                            Text(
                                                              _editBranchResend
                                                                  ? (editCtx.isFirstTurn
                                                                      ? '新会话重发'
                                                                      : '分支重发')
                                                                  : '末尾重发',
                                                              style: TextStyle(
                                                                fontSize: 11.0,
                                                                fontWeight: FontWeight.w600,
                                                                color: _editBranchResend
                                                                    ? t.primary
                                                                    : t.text2,
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ] else ...[
                                                  const SizedBox(width: 6),
                                                  GrassBagFresnelGlassSurface(
                                                    isPill: true,
                                                    innerWell: true,
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 8.5,
                                                      vertical: 4,
                                                    ),
                                                    child: Text(
                                                      '末尾重发',
                                                      style: TextStyle(
                                                        fontSize: 11.0,
                                                        fontWeight: FontWeight.w500,
                                                        color: t.text3,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                                const SizedBox(width: 4),
                                                Tooltip(
                                                  message: '取消编辑',
                                                  excludeFromSemantics: true,
                                                  child: Semantics(
                                                    button: true,
                                                    label: '取消编辑',
                                                    child: GrassBagSpringTap(
                                                      onTap: _cancelEditingMessage,
                                                      pressedScale: 0.88,
                                                      enablePointerGlow: false,
                                                      haptic: true,
                                                      child: SizedBox(
                                                        width: 32,
                                                        height: 32,
                                                        child: Center(
                                                          child: Icon(
                                                            CupertinoIcons.xmark,
                                                            size: 13.5,
                                                            color: t.primary,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                        );
                                      },
                                    ),
                                  GrassBagSmoothDisclosure(
                                    expanded: _activeQuote != null,
                                    duration: const Duration(milliseconds: 180),
                                    reverseDuration: const Duration(milliseconds: 140),
                                    child: _activeQuote == null
                                        ? const SizedBox.shrink()
                                        : Padding(
                                            key: const ValueKey('composer-quote-card'),
                                            padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                      child: GrassBagFresnelGlassSurface(
                                        borderRadius: 14,
                                        innerWell: true,
                                        tintColor: t.primarySoft,
                                        padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                                        child: Row(
                                          crossAxisAlignment: CrossAxisAlignment.center,
                                          children: [
                                            Container(
                                              width: 2.5,
                                              height: 28,
                                              decoration: BoxDecoration(
                                                color: t.primary,
                                                borderRadius: BorderRadius.circular(2),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: GestureDetector(
                                                key: const ValueKey('composer-quote-jump-target'),
                                                behavior: HitTestBehavior.opaque,
                                                onTap: (_activeQuote!.turnId != null &&
                                                        widget.onJumpToTurn != null)
                                                    ? () {
                                                        GrassBagHaptics.selection();
                                                        widget.onJumpToTurn!(_activeQuote!.turnId!);
                                                      }
                                                    : null,
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    Row(
                                                      children: [
                                                        Icon(
                                                          CupertinoIcons.quote_bubble_fill,
                                                          size: 11,
                                                          color: t.primary,
                                                        ),
                                                        const SizedBox(width: 4),
                                                        Text(
                                                          _activeQuote!.sourceLabel ?? '引用回复',
                                                          style: TextStyle(
                                                            fontSize: 11.0,
                                                            fontWeight: FontWeight.w700,
                                                            color: t.primary,
                                                          ),
                                                        ),
                                                        if (_activeQuote!.turnId != null &&
                                                            widget.onJumpToTurn != null) ...[
                                                          const SizedBox(width: 4),
                                                          Icon(
                                                            CupertinoIcons.arrow_up_right,
                                                            size: 10,
                                                            color: t.primary.withValues(alpha: 0.72),
                                                          ),
                                                        ],
                                                      ],
                                                    ),
                                                    const SizedBox(height: 1.5),
                                                    Text(
                                                      _activeQuote!.text.replaceAll('\n', ' '),
                                                      maxLines: 2,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        height: 1.32,
                                                        color: t.text2,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                            Tooltip(
                                              message: '取消引用',
                                              excludeFromSemantics: true,
                                              child: Semantics(
                                                button: true,
                                                label: '取消引用',
                                                child: GrassBagSpringTap(
                                                  onTap: () {
                                                    setState(() => _activeQuote = null);
                                                  },
                                                  pressedScale: 0.88,
                                                  enablePointerGlow: false,
                                                  haptic: true,
                                                  child: SizedBox(
                                                    width: 32,
                                                    height: 32,
                                                    child: Center(
                                                      child: Icon(
                                                        CupertinoIcons.xmark,
                                                        size: 13.5,
                                                        color: t.primary,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  () {
                                    final refsSnapshot =
                                        List<Map<String, dynamic>>.of(_pickedReferences);
                                    return GrassBagSmoothDisclosure(
                                      expanded: refsSnapshot.isNotEmpty,
                                      duration: const Duration(milliseconds: 180),
                                      reverseDuration: const Duration(milliseconds: 140),
                                      child: refsSnapshot.isEmpty
                                          ? const SizedBox.shrink()
                                          : SizedBox(
                                              height: 36,
                                              child: ListView.separated(
                                                scrollDirection: Axis.horizontal,
                                                physics: const BouncingScrollPhysics(),
                                                padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
                                                itemCount: refsSnapshot.length,
                                                separatorBuilder: (_, __) => const SizedBox(width: 6),
                                                itemBuilder: (_, idx) {
                                                  final refItem = refsSnapshot[idx];
                                                final path = (refItem['path'] ?? '').toString();
                                                final label = (refItem['label'] ?? '').toString();
                                                final isSess = refItem['kind'] == 'session';
                                                final parsed = _parseFileLineRange(path);
                                                final slash = parsed.filePath.lastIndexOf('/');
                                                final baseName = slash >= 0
                                                    ? parsed.filePath.substring(slash + 1)
                                                    : parsed.filePath;
                                                final lineTag = parsed.startLine != null
                                                    ? (parsed.endLine != null &&
                                                            parsed.endLine! > parsed.startLine!
                                                        ? ':L${parsed.startLine}-L${parsed.endLine}'
                                                        : ':L${parsed.startLine}')
                                                    : '';
                                                final display = label.isNotEmpty
                                                    ? label
                                                    : '$baseName$lineTag';
                                                return GrassBagFresnelGlassSurface(
                                                  isPill: true,
                                                  innerWell: true,
                                                  tintColor: isSess
                                                      ? t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.12)
                                                      : t.primarySoft,
                                                  height: 28,
                                                  padding: const EdgeInsets.only(left: 8, right: 2),
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      GestureDetector(
                                                        behavior: HitTestBehavior.opaque,
                                                        onTap: !isSess && parsed.filePath.isNotEmpty
                                                            ? () {
                                                                GrassBagHaptics.selection();
                                                                showWorkspaceFilePreviewSheet(
                                                                  context,
                                                                  path: parsed.filePath,
                                                                  title: baseName,
                                                                  initialLine: parsed.startLine,
                                                                  highlightEndLine: parsed.endLine,
                                                                );
                                                              }
                                                            : null,
                                                        child: Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Icon(
                                                              isSess
                                                                  ? CupertinoIcons.chat_bubble_text_fill
                                                                  : previewFileIcon(parsed.filePath),
                                                              size: 12,
                                                              color: isSess ? t.dusk : t.primary,
                                                            ),
                                                            const SizedBox(width: 4.5),
                                                            ConstrainedBox(
                                                              constraints: const BoxConstraints(maxWidth: 168),
                                                              child: Text(
                                                                display,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: TextStyle(
                                                                  fontFamily: isSess ? null : 'monospace',
                                                                  fontSize: 11.5,
                                                                  fontWeight: FontWeight.w600,
                                                                  color: isSess ? t.dusk : t.primary,
                                                                ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                      GrassBagSpringTap(
                                                        pressedScale: 0.86,
                                                        enablePointerGlow: false,
                                                        haptic: true,
                                                        onTap: () => _removePickedReference(path),
                                                        child: SizedBox(
                                                          width: 28,
                                                          height: 28,
                                                          child: Center(
                                                            child: Icon(
                                                              CupertinoIcons.xmark,
                                                              size: 11.5,
                                                              color: isSess ? t.dusk : t.primary,
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                              },
                                              ),
                                            ),
                                    );
                                  }(),
                                  () {
                                    final attsSnapshot =
                                        List<ComposerAttachment>.of(state.pendingAttachments);
                                    return GrassBagSmoothDisclosure(
                                      expanded: attsSnapshot.isNotEmpty,
                                      duration: const Duration(milliseconds: 180),
                                      reverseDuration: const Duration(milliseconds: 140),
                                      child: attsSnapshot.isEmpty
                                          ? const SizedBox.shrink()
                                          : AnimatedContainer(
                                              duration: GrassBagMotion.duration(
                                                context,
                                                const Duration(milliseconds: 180),
                                              ),
                                              curve: Curves.easeOutCubic,
                                              height: attsSnapshot.any(
                                                (a) =>
                                                    classifyPreviewFile(a.name, mimeType: a.mimeType) ==
                                                        PreviewFileKind.rasterImage &&
                                                    a.bytes != null &&
                                                    a.bytes!.isNotEmpty,
                                              )
                                                  ? 70
                                                  : 46,
                                              child: ShaderMask(
                                                blendMode: BlendMode.dstIn,
                                                shaderCallback: (bounds) => const LinearGradient(
                                                  begin: Alignment.centerLeft,
                                                  end: Alignment.centerRight,
                                                  colors: [Colors.white, Colors.white, Colors.transparent],
                                                  stops: [0.0, 0.90, 1.0],
                                                ).createShader(bounds),
                                                child: ListView.separated(
                                                  scrollDirection: Axis.horizontal,
                                                  physics: const BouncingScrollPhysics(),
                                                  padding: const EdgeInsets.fromLTRB(6, 5, 18, 5),
                                                  itemCount: attsSnapshot.length,
                                                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                                                  itemBuilder: (_, idx) {
                                                    final att = attsSnapshot[idx];
                                                    final fileKind = classifyPreviewFile(
                                                      att.name,
                                                      mimeType: att.mimeType,
                                                    );
                                                    final hasImgBytes = fileKind == PreviewFileKind.rasterImage &&
                                                        att.bytes != null &&
                                                        att.bytes!.isNotEmpty;
                                                    if (hasImgBytes) {
                                                      // Keep the 22x22 corner remove button outside the
                                                      // 48x48 thumbnail center so tapping the photo opens
                                                      // the multi-image lightbox without accidental delete!
                                                      final galleryItems = <GrassBagImagePreviewItem>[];
                                                      var galleryStartIdx = 0;
                                                      for (final p in attsSnapshot) {
                                                    final pk = classifyPreviewFile(
                                                      p.name,
                                                      mimeType: p.mimeType,
                                                    );
                                                    if (pk == PreviewFileKind.rasterImage &&
                                                        p.bytes != null &&
                                                        p.bytes!.isNotEmpty) {
                                                      if (p.id == att.id) {
                                                        galleryStartIdx = galleryItems.length;
                                                      }
                                                      galleryItems.add(
                                                        GrassBagImagePreviewItem(
                                                          bytes: p.bytes,
                                                          title: p.name,
                                                          mimeType: p.mimeType,
                                                        ),
                                                      );
                                                    }
                                                  }
                                                  return SizedBox(
                                                    width: 60,
                                                    height: 60,
                                                    child: Stack(
                                                      children: [
                                                        Positioned(
                                                          left: 0,
                                                          bottom: 0,
                                                          child: GestureDetector(
                                                            onTap: () => showImagePreviewDialog(
                                                              context,
                                                              items: galleryItems,
                                                              initialIndex: galleryStartIdx,
                                                            ),
                                                            child: Container(
                                                              width: 48,
                                                              height: 48,
                                                              decoration: ShapeDecoration(
                                                                shape: RoundedSuperellipseBorder(
                                                                  borderRadius: BorderRadius.circular(12),
                                                                  side: BorderSide(
                                                                    color: t.primary.withValues(alpha: 0.35),
                                                                    width: 0.8,
                                                                  ),
                                                                ),
                                                              ),
                                                              clipBehavior: Clip.antiAlias,
                                                              child: Image.memory(
                                                                att.bytes!,
                                                                cacheWidth: 144,
                                                                fit: BoxFit.cover,
                                                                gaplessPlayback: true,
                                                                errorBuilder: (_, __, ___) => Center(
                                                                  child: Icon(
                                                                    CupertinoIcons.photo_fill,
                                                                    size: 16,
                                                                    color: t.primary,
                                                                  ),
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                        Positioned(
                                                          top: 0,
                                                          right: 0,
                                                          child: Semantics(
                                                            button: true,
                                                            label: '移除附件',
                                                            child: Tooltip(
                                                              message: '移除附件',
                                                              excludeFromSemantics: true,
                                                              child: GestureDetector(
                                                                behavior: HitTestBehavior.opaque,
                                                                onTap: () {
                                                                  HapticFeedback.selectionClick();
                                                                  ctrl.removePendingAttachment(att.id);
                                                                },
                                                                child: SizedBox(
                                                                  width: 28,
                                                                  height: 28,
                                                                  child: Align(
                                                                    alignment: Alignment.topRight,
                                                                    child: GrassBagFresnelGlassSurface(
                                                                      isCircle: true,
                                                                      elevated: true,
                                                                      width: 21,
                                                                      height: 21,
                                                                      alignment: Alignment.center,
                                                                      child: Icon(
                                                                        CupertinoIcons.xmark,
                                                                        size: 10.5,
                                                                        color: t.text,
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  );
                                                }
                                                final canPreviewBytes =
                                                    att.bytes != null && att.bytes!.isNotEmpty;
                                                return Center(
                                                  child: GrassBagFresnelGlassSurface(
                                                    isPill: true,
                                                    innerWell: true,
                                                    tintColor: t.primarySoft,
                                                    height: 34,
                                                    padding: const EdgeInsets.only(left: 10, right: 0),
                                                    child: Row(
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        GestureDetector(
                                                          behavior: HitTestBehavior.opaque,
                                                          onTap: canPreviewBytes
                                                              ? () {
                                                                  HapticFeedback.selectionClick();
                                                                  showMemoryFilePreviewSheet(
                                                                    context,
                                                                    name: att.name,
                                                                    bytes: att.bytes!,
                                                                    mimeType: att.mimeType,
                                                                  );
                                                                }
                                                              : null,
                                                          child: Row(
                                                            mainAxisSize: MainAxisSize.min,
                                                            children: [
                                                              Icon(
                                                                previewFileIcon(
                                                                  att.name,
                                                                  mimeType: att.mimeType,
                                                                ),
                                                                size: 13,
                                                                color: t.primary,
                                                              ),
                                                              const SizedBox(width: 5),
                                                              ConstrainedBox(
                                                                constraints: const BoxConstraints(maxWidth: 132),
                                                                child: Text(
                                                                  att.name,
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize: 11.5,
                                                                    fontWeight: FontWeight.w600,
                                                                    color: t.primary,
                                                                  ),
                                                                ),
                                                              ),
                                                              if (att.sizeBytes > 0) ...[
                                                                const SizedBox(width: 4),
                                                                Text(
                                                                  att.humanSize,
                                                                  style: TextStyle(
                                                                    fontSize: 11,
                                                                    fontFeatures: const [
                                                                      FontFeature.tabularFigures(),
                                                                    ],
                                                                    color: t.primary.withValues(alpha: 0.72),
                                                                  ),
                                                                ),
                                                              ],
                                                            ],
                                                          ),
                                                        ),
                                                        Tooltip(
                                                          message: '移除附件',
                                                          child: GestureDetector(
                                                            behavior: HitTestBehavior.opaque,
                                                            onTap: () {
                                                              HapticFeedback.selectionClick();
                                                              ctrl.removePendingAttachment(att.id);
                                                            },
                                                            child: SizedBox(
                                                              width: 34,
                                                              height: 34,
                                                              child: Center(
                                                                child: Icon(
                                                                  CupertinoIcons.xmark_circle_fill,
                                                                  size: 15.5,
                                                                  color: t.primary.withValues(alpha: 0.78),
                                                                ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                );
                                              },
                                              ),
                                            ),
                                      ),
                                    );
                                  }(),
                                  AnimatedSize(
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 210),
                                      reduced: const Duration(milliseconds: 1),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    alignment: Alignment.bottomCenter,
                                    child: state.queuedMessages.isEmpty
                                        ? const SizedBox.shrink()
                                        : () {
                                            final steerItems = [
                                              for (final q in state.queuedMessages)
                                                if (q.mode == 'steer') q,
                                            ];
                                            final queueItems = [
                                              for (final q in state.queuedMessages)
                                                if (q.mode != 'steer') q,
                                            ];
                                            final ordered = [
                                              ...steerItems,
                                              ...queueItems,
                                            ];
                                            final isQueuePaused = !state.isStreaming;
                                            final headerLabel = isQueuePaused
                                                ? '待发队列已暂停 (${ordered.length})'
                                                : (steerItems.isNotEmpty && queueItems.isNotEmpty
                                                    ? '插话 ${steerItems.length} · 排队 ${queueItems.length}'
                                                    : (steerItems.isNotEmpty
                                                        ? '即将插话 (${steerItems.length}) · 下步生效'
                                                        : '待发队列 (${queueItems.length}) · 本轮后发送'));
                                            var queueOrder = 0;
                                            final narrowQueueRow = MediaQuery.sizeOf(context).width < 395;
                                            return Padding(
                                              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                              child: GrassBagFresnelGlassSurface(
                                                borderRadius: 16,
                                                innerWell: true,
                                                padding: const EdgeInsets.fromLTRB(10, 8, 8, 7),
                                                child: ConstrainedBox(
                                                  constraints: const BoxConstraints(maxHeight: 164),
                                                  child: SingleChildScrollView(
                                                    physics: const BouncingScrollPhysics(),
                                                    child: Column(
                                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                                      mainAxisSize: MainAxisSize.min,
                                                      children: [
                                                        Row(
                                                          children: [
                                                            if (steerItems.isNotEmpty || isQueuePaused) ...[
                                                              Container(
                                                                width: 6,
                                                                height: 6,
                                                                decoration: BoxDecoration(
                                                                  color: isQueuePaused ? t.warn : t.primary,
                                                                  shape: BoxShape.circle,
                                                                ),
                                                              ),
                                                              const SizedBox(width: 6),
                                                            ],
                                                            Expanded(
                                                              child: Text(
                                                                headerLabel,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: TextStyle(
                                                                  fontSize: 11,
                                                                  fontWeight: FontWeight.w600,
                                                                  color: isQueuePaused
                                                                      ? t.warn
                                                                      : (steerItems.isNotEmpty
                                                                          ? t.primary
                                                                          : t.text3),
                                                                ),
                                                              ),
                                                            ),
                                                            if (isQueuePaused && ordered.isNotEmpty) ...[
                                                              GrassBagSpringTap(
                                                                key: const ValueKey('queue-resume-send-btn'),
                                                                pressedScale: 0.92,
                                                                enablePointerGlow: false,
                                                                haptic: true,
                                                                onTap: () {
                                                                  final first = ordered.first;
                                                                  if (first.hasAttachments) {
                                                                    ctrl.showToast(
                                                                      '该排队消息含附件，将在连接恢复或上一轮结束后自动发出',
                                                                      tone: ToastTone.info,
                                                                    );
                                                                    return;
                                                                  }
                                                                  unawaited(() async {
                                                                    final removed = await ctrl.removeQueuedMessage(first.id);
                                                                    if (!mounted || !removed) return;
                                                                    if (first.hasText) {
                                                                      await ctrl.sendPrompt(
                                                                        first.text,
                                                                        includePendingAttachments: false,
                                                                      );
                                                                    }
                                                                  }());
                                                                },
                                                                child: GrassBagFresnelGlassSurface(
                                                                  isPill: true,
                                                                  innerWell: true,
                                                                  tintColor: t.primarySoft,
                                                                  padding: const EdgeInsets.symmetric(
                                                                    horizontal: 8.5,
                                                                    vertical: 4,
                                                                  ),
                                                                  child: Text(
                                                                    '立即发送',
                                                                    style: TextStyle(
                                                                      fontSize: 11,
                                                                      fontWeight: FontWeight.w600,
                                                                      color: t.primary,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                              const SizedBox(width: 4),
                                                            ],
                                                            if (ordered.length >= 2)
                                                              GrassBagSpringTap(
                                                                pressedScale: 0.92,
                                                                enablePointerGlow: false,
                                                                haptic: true,
                                                                onTap: () => unawaited(ctrl.clearQueuedMessages()),
                                                                child: Padding(
                                                                  padding: const EdgeInsets.symmetric(
                                                                    horizontal: 8,
                                                                    vertical: 5,
                                                                  ),
                                                                  child: Text(
                                                                    '清空',
                                                                    style: TextStyle(
                                                                      fontSize: 11,
                                                                      fontWeight: FontWeight.w500,
                                                                      color: t.text3,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                          ],
                                                        ),
                                                        const SizedBox(height: 5),
                                                        for (var idx = 0; idx < ordered.length; idx++)
                                                          () {
                                                            final q = ordered[idx];
                                                            final isSteer = q.mode == 'steer';
                                                            final qNum = isSteer ? 0 : ++queueOrder;
                                                            return Column(
                                                              mainAxisSize: MainAxisSize.min,
                                                              children: [
                                                                if (idx > 0)
                                                                  Divider(
                                                                    height: 1,
                                                                    thickness: 0.5,
                                                                    color: t.sep.withValues(alpha: 0.65),
                                                                  ),
                                                                Padding(
                                                                  padding: const EdgeInsets.symmetric(vertical: 4),
                                                                  child: Row(
                                                                    children: [
                                                                      Container(
                                                                        padding: const EdgeInsets.symmetric(
                                                                          horizontal: 6,
                                                                          vertical: 2.5,
                                                                        ),
                                                                        decoration: ShapeDecoration(
                                                                          color: isSteer ? t.primarySoft : t.fill2,
                                                                          shape: RoundedSuperellipseBorder(
                                                                            borderRadius: BorderRadius.circular(7),
                                                                            side: BorderSide(
                                                                              color: isSteer
                                                                                  ? t.primary.withValues(alpha: 0.28)
                                                                                  : t.sep,
                                                                              width: 0.55,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                        child: Row(
                                                                          mainAxisSize: MainAxisSize.min,
                                                                          children: [
                                                                            if (isSteer) ...[
                                                                              Icon(
                                                                                CupertinoIcons.arrow_turn_down_right,
                                                                                size: 9.5,
                                                                                color: t.primary,
                                                                              ),
                                                                              const SizedBox(width: 3),
                                                                            ],
                                                                            Text(
                                                                              isSteer ? '插话' : '#$qNum',
                                                                              style: TextStyle(
                                                                                fontSize: 10,
                                                                                fontWeight: FontWeight.w600,
                                                                                fontFeatures: const [
                                                                                  FontFeature.tabularFigures(),
                                                                                ],
                                                                                color: isSteer ? t.primary : t.text2,
                                                                              ),
                                                                            ),
                                                                          ],
                                                                        ),
                                                                      ),
                                                                      const SizedBox(width: 7),
                                                                      Expanded(
                                                                        child: GestureDetector(
                                                                          behavior: HitTestBehavior.opaque,
                                                                          onTap: () {
                                                                            HapticFeedback.selectionClick();
                                                                            if (q.canEditText) {
                                                                              _showEditQueuedDialog(context, q);
                                                                            } else {
                                                                              showGrassBagSheet<void>(
                                                                                context,
                                                                                title: '待发消息（含附件）',
                                                                                subtitle: '含 ${q.attachmentCount} 个附件；收回文字到输入框时不会带回已上传附件',
                                                                                icon: CupertinoIcons.paperclip,
                                                                                preferredHeight: 240,
                                                                                bodyBuilder: (sheetCtx) => Column(
                                                                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                                                                  mainAxisSize: MainAxisSize.min,
                                                                                  children: [
                                                                                    if (q.hasText) ...[
                                                                                      Text(
                                                                                        q.text,
                                                                                        maxLines: 4,
                                                                                        overflow: TextOverflow.ellipsis,
                                                                                        style: TextStyle(fontSize: 13, color: t.text2),
                                                                                      ),
                                                                                      const SizedBox(height: 12),
                                                                                      GrassBagSecondaryGlassButton(
                                                                                        label: '收回文字到输入框（不含附件）',
                                                                                        icon: CupertinoIcons.arrow_down_left,
                                                                                        height: 40,
                                                                                        tier: state.glassTier,
                                                                                        insideGlass: true,
                                                                                        onTap: () {
                                                                                          Navigator.of(sheetCtx).pop();
                                                                                          _flushDraftSync();
                                                                                          unawaited(ctrl.recallQueuedMessage(q.id));
                                                                                        },
                                                                                      ),
                                                                                      const SizedBox(height: 8),
                                                                                    ],
                                                                                    GrassBagSecondaryGlassButton(
                                                                                      label: '移出待发队列',
                                                                                      icon: CupertinoIcons.trash,
                                                                                      height: 40,
                                                                                      tier: state.glassTier,
                                                                                      insideGlass: true,
                                                                                      destructive: true,
                                                                                      onTap: () {
                                                                                        Navigator.of(sheetCtx).pop();
                                                                                        unawaited(ctrl.removeQueuedMessage(q.id));
                                                                                      },
                                                                                    ),
                                                                                  ],
                                                                                ),
                                                                              );
                                                                            }
                                                                          },
                                                                          child: Row(
                                                                            children: [
                                                                              Expanded(
                                                                                child: Text(
                                                                                  q.text.replaceAll('\n', ' '),
                                                                                  maxLines: 2,
                                                                                  overflow: TextOverflow.ellipsis,
                                                                                  style: TextStyle(
                                                                                    fontSize: 12.5,
                                                                                    height: 1.32,
                                                                                    color: t.text,
                                                                                  ),
                                                                                ),
                                                                              ),
                                                                              if (q.attachmentCount > 0 && q.hasText) ...[
                                                                                const SizedBox(width: 5),
                                                                                Icon(
                                                                                  CupertinoIcons.paperclip,
                                                                                  size: 11,
                                                                                  color: t.text3,
                                                                                ),
                                                                                Text(
                                                                                  '${q.attachmentCount}',
                                                                                  style: TextStyle(
                                                                                    fontSize: 10.5,
                                                                                    fontFeatures: const [
                                                                                      FontFeature.tabularFigures(),
                                                                                    ],
                                                                                    color: t.text3,
                                                                                  ),
                                                                                ),
                                                                              ],
                                                                            ],
                                                                          ),
                                                                        ),
                                                                      ),
                                                                      if (!isSteer) ...[
                                                                        const SizedBox(width: 4),
                                                                        GrassBagSpringTap(
                                                                          enablePointerGlow: false,
                                                                          pressedScale: 0.92,
                                                                          haptic: true,
                                                                          onTap: () => unawaited(
                                                                            ctrl.promoteQueuedMessage(q.id),
                                                                          ),
                                                                          child: GrassBagFresnelGlassSurface(
                                                                            isPill: true,
                                                                            innerWell: true,
                                                                            interactive: true,
                                                                            tintColor: t.primarySoft,
                                                                            padding: const EdgeInsets.symmetric(
                                                                              horizontal: 8,
                                                                              vertical: 4.5,
                                                                            ),
                                                                            child: Text(
                                                                              '改插话',
                                                                              style: TextStyle(
                                                                                fontSize: 11,
                                                                                fontWeight: FontWeight.w600,
                                                                                color: t.primary,
                                                                              ),
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      ],
                                                                      const SizedBox(width: 2),
                                                                      if (q.canEditText && !narrowQueueRow)
                                                                        Tooltip(
                                                                          message: '编辑待发消息',
                                                                          child: GrassBagSpringTap(
                                                                            pressedScale: 0.88,
                                                                            haptic: true,
                                                                            onTap: () => _showEditQueuedDialog(context, q),
                                                                            child: SizedBox(
                                                                              width: 34,
                                                                              height: 34,
                                                                              child: Center(
                                                                                child: Icon(
                                                                                  CupertinoIcons.pencil,
                                                                                  size: 13.5,
                                                                                  color: t.text3,
                                                                                ),
                                                                              ),
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      if (!narrowQueueRow)
                                                                        Tooltip(
                                                                          message: '收回到输入框修改',
                                                                          child: GrassBagSpringTap(
                                                                            pressedScale: 0.88,
                                                                            haptic: true,
                                                                            onTap: () {
                                                                              _flushDraftSync();
                                                                              unawaited(
                                                                                ctrl.recallQueuedMessage(q.id),
                                                                              );
                                                                            },
                                                                            child: SizedBox(
                                                                              width: 34,
                                                                              height: 34,
                                                                              child: Center(
                                                                                child: Icon(
                                                                                  CupertinoIcons.arrow_down_left,
                                                                                  size: 13.5,
                                                                                  color: t.text3,
                                                                                ),
                                                                              ),
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      const SizedBox(width: 2),
                                                                      Tooltip(
                                                                        message: '移出队列',
                                                                        child: GrassBagSpringTap(
                                                                          pressedScale: 0.88,
                                                                          haptic: true,
                                                                          onTap: () => unawaited(
                                                                            ctrl.removeQueuedMessage(q.id),
                                                                          ),
                                                                          child: SizedBox(
                                                                            width: 34,
                                                                            height: 34,
                                                                            child: Center(
                                                                              child: Icon(
                                                                                CupertinoIcons.xmark,
                                                                                size: 13.5,
                                                                                color: t.text3,
                                                                              ),
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ),
                                                                ),
                                                              ],
                                                            );
                                                          }(),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            );
                                          }(),
                                  ),
                                  RepaintBoundary(
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.translucent,
                                      onTap: () {
                                        if (_streamModeDeckOpen) {
                                          _setStreamModeDeckOpen(false);
                                        }
                                        if (!widget.focusNode.hasFocus) {
                                          widget.focusNode.requestFocus();
                                        }
                                      },
                                      child: Padding(
                                        padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment: CrossAxisAlignment.stretch,
                                          children: [
                                            Scrollbar(
                                              controller: _inputScrollCtrl,
                                              radius: const Radius.circular(3),
                                              thickness: 2.5,
                                              child: Focus(
                                                canRequestFocus: false,
                                                skipTraversal: true,
                                                onKeyEvent: _handleComposerKeyEvent,
                                                child: TextField(
                                                  scrollController: _inputScrollCtrl,
                                                  controller: widget.controller,
                                                  undoController: _undoCtrl,
                                                  focusNode: widget.focusNode,
                                              minLines: 1,
                                              maxLines: effectiveTextMaxLines,
                                              keyboardType: TextInputType.multiline,
                                              // Honors user-configurable Enter-to-send across mobile soft IME
                                              // and hardware/desktop keyboards alike!
                                              textInputAction: state.enterToSend
                                                  ? TextInputAction.send
                                                  : TextInputAction.newline,
                                              // Empty onEditingComplete prevents Flutter's default unfocus() on IME actions,
                                              // keeping the Android/iOS soft keyboard smoothly open across messages!
                                              onEditingComplete: () {},
                                              onSubmitted: state.enterToSend
                                                  ? (_) {
                                                      if (isGrassBagContextMenuOpen) return;
                                                      final comp = widget.controller.value.composing;
                                                      if (comp.isValid && !comp.isCollapsed) return;
                                                      final now = DateTime.now().millisecondsSinceEpoch;
                                                      if ((now - _lastImeComposingEndMs) < 110) return;
                                                      if (_mentionTrigger != null) return;
                                                      unawaited(_submit());
                                                    }
                                                  : null,
                                              contextMenuBuilder:
                                                  buildGrassBagEditableContextMenuWithPasteFallback(
                                                onEmptyPlainClipboardPaste: () =>
                                                    _tryPasteClipboardBinaryAttachment(
                                                  showEmptyToast: true,
                                                ),
                                              ),
                                              contentInsertionConfiguration:
                                                  ContentInsertionConfiguration(
                                                allowedMimeTypes: const <String>[
                                                  'image/png',
                                                  'image/jpeg',
                                                  'image/webp',
                                                  'image/gif',
                                                ],
                                                onContentInserted: (KeyboardInsertedContent data) {
                                                  final bytes = data.data;
                                                  if (bytes == null || bytes.isEmpty) return;
                                                  final mime = data.mimeType.isNotEmpty
                                                      ? data.mimeType
                                                      : 'image/png';
                                                  final ext = switch (mime.toLowerCase()) {
                                                    'image/jpeg' => 'jpg',
                                                    'image/webp' => 'webp',
                                                    'image/gif' => 'gif',
                                                    _ => 'png',
                                                  };
                                                  final ts =
                                                      DateTime.now().millisecondsSinceEpoch;
                                                  HapticFeedback.selectionClick();
                                                  ctrl.addPendingAttachment(
                                                    ComposerAttachment(
                                                      id: 'paste-$ts',
                                                      name: 'pasted_$ts.$ext',
                                                      mimeType: mime,
                                                      sizeBytes: bytes.length,
                                                      bytes: bytes,
                                                    ),
                                                  );
                                                },
                                              ),
                                              style: TextStyle(
                                                fontSize: 15,
                                                height: 1.4,
                                                letterSpacing: -0.15,
                                                color: t.text,
                                              ),
                                              decoration: InputDecoration(
                                                hintMaxLines: 1,
                                                hintText: state.isStopping
                                                    ? '正在停止当前生成…'
                                                    : (isHostNeedsAuth
                                                        ? '请点击下方「待授权」完成授权…'
                                                        : (needsModelConfig
                                                            ? '登录 DeepSeek 或添加 API Key 后即可对话…'
                                                            : (_activeQuote != null
                                                                ? '输入你对引用内容的提问…'
                                                                : (state.pendingAttachments.isNotEmpty
                                                                    ? '添加说明，或直接发送附件…'
                                                                    : ((hasTakeover && _takeoverCollapsed)
                                                                        ? '当前有待确认操作，点击上方横条展开处理'
                                                                        : (state.isStreaming
                                                                            ? (state.busyEnterMode == 'steer'
                                                                                ? '生成中，输入内容可直接插话…'
                                                                                : '生成中，输入内容可排队发送…')
                                                                            : (state.planMode
                                                                                ? '计划模式：先出方案，确认后执行…'
                                                                                : (state.isTemporaryChat
                                                                                    ? (isDesktopPlatform
                                                                                        ? (state.enterToSend
                                                                                            ? '发送临时消息（关闭自动清理 · Enter 发送）'
                                                                                            : '发送临时消息（关闭自动清理 · ⌘/Ctrl+Enter 发送）')
                                                                                        : '发送临时消息（不保存记录与文件）…')
                                                                                    : (isDesktopPlatform
                                                                                        ? (state.enterToSend
                                                                                            ? '给 GrassBag 发消息…（Enter 发送 · Shift+Enter 换行）'
                                                                                            : '给 GrassBag 发消息…（⌘/Ctrl+Enter 发送 · Enter 换行）')
                                                                                        : (state.enterToSend
                                                                                            ? '给 GrassBag 发消息…（回车发送）'
                                                                                            : '给 GrassBag 发消息…')))))))))),
                                                hintStyle: TextStyle(
                                                  fontSize: 15,
                                                  letterSpacing: -0.15,
                                                  color: t.isDark
                                                      ? t.text2.withValues(alpha: 0.68)
                                                      : t.text3,
                                                ),
                                                isDense: true,
                                                  contentPadding:
                                                      const EdgeInsets.symmetric(vertical: 4),
                                                  border: InputBorder.none,
                                                ),
                                                ),
                                              ),
                                            ),
                                            ValueListenableBuilder<TextEditingValue>(
                                              valueListenable: widget.controller,
                                              builder: (ctx, val, _) {
                                                final len = val.text.length;
                                                final newlineCount = '\n'.allMatches(val.text).length;
                                                final showExpand = len >= 90 || newlineCount >= 2;
                                                final showCount = len >= 2000;
                                                final slashArgHint =
                                                    ChatComposerDock.slashCommandArgumentHintFor(
                                                  val.text,
                                                );
                                                if (!showExpand && !showCount && slashArgHint == null) {
                                                  return const SizedBox.shrink();
                                                }
                                                final warn = len >= 8000;
                                                return Padding(
                                                  padding: const EdgeInsets.only(top: 2),
                                                  child: Row(
                                                    children: [
                                                      if (slashArgHint != null)
                                                        Expanded(
                                                          child: Row(
                                                            children: [
                                                              Icon(
                                                                CupertinoIcons.command,
                                                                size: 11,
                                                                color: t.primary.withValues(alpha: 0.78),
                                                              ),
                                                              const SizedBox(width: 4),
                                                              Expanded(
                                                                child: Text(
                                                                  slashArgHint,
                                                                  key: const ValueKey(
                                                                    'composer-slash-arg-hint',
                                                                  ),
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize: 11,
                                                                    fontWeight: FontWeight.w500,
                                                                    color: t.text3,
                                                                  ),
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        )
                                                      else
                                                        const Spacer(),
                                                      if (showCount) ...[
                                                        Text(
                                                          '$len 字',
                                                          style: TextStyle(
                                                            fontSize: 10.5,
                                                            fontWeight: FontWeight.w500,
                                                            fontFeatures: const [
                                                              FontFeature.tabularFigures(),
                                                            ],
                                                            color: warn ? t.warn : t.text3,
                                                          ),
                                                        ),
                                                        if (showExpand) const SizedBox(width: 8),
                                                      ],
                                                      if (showExpand)
                                                        Tooltip(
                                                          message: '展开长文编辑器',
                                                          child: GrassBagSpringTap(
                                                            key: const ValueKey(
                                                              'composer-expand-editor-btn',
                                                            ),
                                                            onTap: _openExpandedComposerSheet,
                                                            pressedScale: 0.92,
                                                            enablePointerGlow: false,
                                                            haptic: true,
                                                            child: Padding(
                                                              padding: const EdgeInsets.symmetric(
                                                                horizontal: 8,
                                                                vertical: 5,
                                                              ),
                                                              child: Row(
                                                                mainAxisSize: MainAxisSize.min,
                                                                children: [
                                                                  Icon(
                                                                    CupertinoIcons
                                                                        .arrow_up_left_arrow_down_right,
                                                                    size: 11,
                                                                    color: t.text3,
                                                                  ),
                                                                  const SizedBox(width: 3),
                                                                  Text(
                                                                    '展开编辑',
                                                                    style: TextStyle(
                                                                      fontSize: 10.5,
                                                                      fontWeight: FontWeight.w500,
                                                                      color: t.text3,
                                                                    ),
                                                                  ),
                                                                ],
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                    ],
                                                  ),
                                                );
                                              },
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                          MediaQuery.withClampedTextScaling(
                            maxScaleFactor: 1.25,
                            child: LayoutBuilder(
                            builder: (ctx, rowBox) {
                              final hasExtraStreamActions =
                                  (state.isStreaming || state.isStopping) && hasText;
                              final veryTightRow = rowBox.maxWidth < 240;
                              final tightRow = rowBox.maxWidth < (hasExtraStreamActions ? 416 : 316);
                              final showInlineRing =
                                  !veryTightRow && !(tightRow && hasExtraStreamActions);
                              return Row(
                            children: [
                              // Clean borderless Apple iOS 27 concentric '+' orb inside the floating glass composer
                              // (ZERO nested wireframe rings — rotates 45° into accented '×' when open!
                              // Long-press lifts orb & opens one-thumb iOS Liquid Glass quick-action menu!)
                              () {
                                final effectiveTier =
                                    resolveEffectiveGlassTier(context, state.glassTier);
                                final isSolid = effectiveTier == GrassBagGlassTier.solid;
                                Widget buildPlusVisual() {
                                  final plusIcon = AnimatedRotation(
                                    turns: _plusOpen ? 0.125 : 0.0,
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 240),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    child: Icon(
                                      CupertinoIcons.plus,
                                      size: 19,
                                      color: _plusOpen ? t.primary : t.text2,
                                    ),
                                  );
                                  return AnimatedContainer(
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 220),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    width: 36,
                                    height: 36,
                                    decoration: BoxDecoration(
                                      color: _plusOpen
                                          ? t.primary.withValues(alpha: t.isDark ? 0.26 : 0.16)
                                          : (t.isDark
                                              ? Colors.white.withValues(alpha: 0.10)
                                              : Colors.black.withValues(alpha: 0.055)),
                                      shape: BoxShape.circle,
                                      border: isSolid
                                          ? Border.all(
                                              color: _plusOpen
                                                  ? t.primary.withValues(alpha: t.isDark ? 0.42 : 0.28)
                                                  : t.sep,
                                              width: 0.65,
                                            )
                                          : null,
                                    ),
                                    child: plusIcon,
                                  );
                                }
                                final plusBtn = GrassBagGlassLongPressTrigger(
                                  tier: state.glassTier,
                                  isCircle: true,
                                  onWillOpen: () {
                                    if (_plusOpen) _setPlusOpen(false);
                                    if (_streamModeDeckOpen) _setStreamModeDeckOpen(false);
                                  },
                                  menuBuilder: _buildPlusLongPressMenu,
                                  liftedBuilder: (_) => buildPlusVisual(),
                                  child: GrassBagSpringTap(
                                    key: const ValueKey('composer-plus-btn'),
                                    onTap: _togglePlus,
                                    pressedScale: 0.88,
                                    enablePointerGlow: false,
                                    haptic: true,
                                    child: buildPlusVisual(),
                                  ),
                                );
                                return Tooltip(
                                  message: _plusOpen ? '收起快捷面板' : '点击展开面板 · 长按快捷操作',
                                  excludeFromSemantics: true,
                                  child: Semantics(
                                    button: true,
                                    label: _plusOpen ? '收起快捷面板' : '添加附件与快捷选项',
                                    child: plusBtn,
                                  ),
                                );
                              }(),
                              const SizedBox(width: 7),

                              // Concentric Model & Effort Pill (`height: 36`, `radius: 18 = 28 - 10`)
                              // Short tap opens full Model Sheet; Long-press lifts pill & blooms
                              // Apple iOS 27 Liquid Glass Thinking-Effort & Quick-Switch menu!
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: () {
                                      final IconData pillIcon;
                                      final Color pillIconColor;
                                      final String pillLabel;
                                      final String? effortBadge;
                                      final Color pillTextColor;
                                      final VoidCallback pillTap;
                                      if (isHostNeedsAuth) {
                                        pillIcon = CupertinoIcons.lock_shield_fill;
                                        pillIconColor = t.primary;
                                        pillLabel = '待授权';
                                        effortBadge = null;
                                        pillTextColor = t.primary;
                                        pillTap = () => showRemoteHostAuthSheet(
                                              context,
                                              ref,
                                              ref.read(appProvider).activeHost,
                                            );
                                      } else if (!hasCachedModelWhileReconnecting &&
                                          (isHostConnecting || isHydratingModels)) {
                                        pillIcon = CupertinoIcons.sparkles;
                                        pillIconColor = t.text3;
                                        pillLabel = isHydratingModels
                                            ? '同步中…'
                                            : (state.connectionPhase == ConnectionPhase.reconnecting
                                                ? '重连中…'
                                                : '连接中…');
                                        effortBadge = null;
                                        pillTextColor = t.text3;
                                        pillTap = () => showHostQuickSheet(
                                              context,
                                              ref,
                                              onOpenHostSettings: widget.onOpenHostSettings,
                                            );
                                      } else if (!isHostConnected && !hasCachedModelWhileReconnecting) {
                                        pillIcon = CupertinoIcons.wifi_exclamationmark;
                                        pillIconColor = t.warn;
                                        pillLabel = '未连接';
                                        effortBadge = null;
                                        pillTextColor = t.warn;
                                        pillTap = () => showHostQuickSheet(
                                              context,
                                              ref,
                                              onOpenHostSettings: widget.onOpenHostSettings,
                                            );
                                      } else if (needsModelConfig ||
                                          (!state.hasAvailableModels && state.activeModelId.isEmpty)) {
                                        pillIcon = CupertinoIcons.sparkles;
                                        pillIconColor = t.warn;
                                        pillLabel = '配置模型';
                                        effortBadge = null;
                                        pillTextColor = t.warn;
                                        pillTap = () {
                                          if (widget.onOpenModelSettings != null) {
                                            widget.onOpenModelSettings!();
                                          } else {
                                            showModelSheet(
                                              context,
                                              ref,
                                              onOpenModelSettings: widget.onOpenModelSettings,
                                            );
                                          }
                                        };
                                      } else {
                                        pillIcon = CupertinoIcons.sparkles;
                                        pillIconColor = t.primary;
                                        pillLabel = state.activeModelId.isNotEmpty
                                            ? state.modelShort
                                            : (state.fallbackModelShort.isNotEmpty
                                                ? state.fallbackModelShort
                                                : state.modelShort);
                                        final resolvedEffort = state.modelEffort.isNotEmpty
                                            ? state.modelEffort
                                            : state.fallbackModelEffort;
                                        effortBadge = resolvedEffort.isNotEmpty
                                            ? resolvedEffort
                                            : null;
                                        pillTextColor = t.text;
                                        pillTap = () => showModelSheet(
                                              context,
                                              ref,
                                              onOpenModelSettings: widget.onOpenModelSettings,
                                            );
                                      }
                                      final effectiveTier =
                                          resolveEffectiveGlassTier(context, state.glassTier);
                                      final isSolid = effectiveTier == GrassBagGlassTier.solid;
                                      final showEffortChip = effortBadge != null &&
                                          !veryTightRow &&
                                          !(tightRow && hasExtraStreamActions);
                                      Widget buildModelPillVisual() {
                                        return Container(
                                          height: 36,
                                          padding: EdgeInsets.symmetric(horizontal: tightRow ? 9 : 11),
                                          decoration: ShapeDecoration(
                                            color: t.isDark
                                                ? Colors.white.withValues(alpha: 0.09)
                                                : Colors.black.withValues(alpha: 0.055),
                                            shape: StadiumBorder(
                                              side: isSolid
                                                  ? BorderSide(color: t.sep, width: 0.65)
                                                  : BorderSide.none,
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(pillIcon, size: 13.5, color: pillIconColor),
                                              const SizedBox(width: 5),
                                              Flexible(
                                                child: Text(
                                                  pillLabel,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.w500,
                                                    letterSpacing: -0.1,
                                                    color: pillTextColor,
                                                  ),
                                                ),
                                              ),
                                              if (showEffortChip) ...[
                                                const SizedBox(width: 4),
                                                Semantics(
                                                  button: state.canCycleEffort,
                                                  label: '思考深度：$effortBadge',
                                                  hint: state.canCycleEffort
                                                      ? '点击切换或左右滑动调节思考深度'
                                                      : null,
                                                  child: GestureDetector(
                                                    key: const ValueKey('composer-effort-chip'),
                                                    behavior: HitTestBehavior.opaque,
                                                    onTap: state.canCycleEffort
                                                        ? _cycleReasoningEffort
                                                        : null,
                                                    onHorizontalDragStart: state.canCycleEffort
                                                        ? (_) => _effortScrubAccum = 0.0
                                                        : null,
                                                    onHorizontalDragUpdate: state.canCycleEffort
                                                        ? (d) {
                                                            _effortScrubAccum += d.delta.dx;
                                                            if (_effortScrubAccum.abs() >= 22.0) {
                                                              final step =
                                                                  _effortScrubAccum > 0 ? 1 : -1;
                                                              _effortScrubAccum = 0.0;
                                                              _stepReasoningEffort(step);
                                                            }
                                                          }
                                                        : null,
                                                    onHorizontalDragEnd: state.canCycleEffort
                                                        ? (_) => _effortScrubAccum = 0.0
                                                        : null,
                                                    onHorizontalDragCancel: state.canCycleEffort
                                                        ? () => _effortScrubAccum = 0.0
                                                        : null,
                                                    child: Padding(
                                                      padding: const EdgeInsets.symmetric(
                                                        horizontal: 3,
                                                        vertical: 4,
                                                      ),
                                                      child: Row(
                                                        mainAxisSize: MainAxisSize.min,
                                                        children: [
                                                          Container(
                                                            width: 1.0,
                                                            height: 11.0,
                                                            margin: const EdgeInsets.only(right: 5.5),
                                                            color: t.sep,
                                                          ),
                                                          AnimatedSwitcher(
                                                            duration: GrassBagMotion.duration(
                                                              context,
                                                              const Duration(milliseconds: 200),
                                                            ),
                                                            switchInCurve:
                                                                GrassBagMotion.nonOverlappingInCurve,
                                                            switchOutCurve:
                                                                GrassBagMotion.nonOverlappingOutCurve,
                                                            transitionBuilder: (child, anim) =>
                                                                FadeTransition(
                                                              opacity: anim,
                                                              child: ScaleTransition(
                                                                scale: Tween<double>(
                                                                  begin: 0.88,
                                                                  end: 1.0,
                                                                ).animate(anim),
                                                                child: child,
                                                              ),
                                                            ),
                                                            child: Row(
                                                              key: ValueKey(
                                                                'effort:$effortBadge:${state.activeEffortDepth}',
                                                              ),
                                                              mainAxisSize: MainAxisSize.min,
                                                              children: [
                                                                if (state.activeEffortDepth >= 0 &&
                                                                    !tightRow) ...[
                                                                  GrassBagEffortDepthBars(
                                                                    level: state.activeEffortDepth,
                                                                    activeColor: t.primary,
                                                                    inactiveColor: t.primary
                                                                        .withValues(alpha: 0.24),
                                                                    compact: true,
                                                                  ),
                                                                  const SizedBox(width: 4),
                                                                ],
                                                                Text(
                                                                  effortBadge!,
                                                                  style: TextStyle(
                                                                    fontSize: 11,
                                                                    fontWeight: FontWeight.w600,
                                                                    color: t.primary,
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                              const SizedBox(width: 3),
                                              Icon(CupertinoIcons.chevron_down, size: 11, color: t.text3),
                                            ],
                                          ),
                                        );
                                      }
                                      return Tooltip(
                                        message: state.canCycleEffort
                                            ? '点击切换模型 · 滑动或点击标签调节思考深度 · 长按快捷菜单'
                                            : '点击切换模型 · 长按快捷操作',
                                        child: GrassBagGlassLongPressTrigger(
                                          key: const ValueKey('composer-model-pill-trigger'),
                                          tier: state.glassTier,
                                          anticipationBorderRadius: 18.0,
                                          onWillOpen: () {
                                            if (_plusOpen) _setPlusOpen(false);
                                            if (_streamModeDeckOpen) {
                                              _setStreamModeDeckOpen(false);
                                            }
                                          },
                                          menuBuilder: _buildModelLongPressMenu,
                                          liftedBuilder: (_) => buildModelPillVisual(),
                                          child: GrassBagSpringTap(
                                            key: const ValueKey('composer-model-pill'),
                                            onTap: () {
                                              if (_plusOpen) _setPlusOpen(false);
                                              pillTap();
                                            },
                                            pressedScale: 0.94,
                                            enablePointerGlow: false,
                                            haptic: true,
                                            child: buildModelPillVisual(),
                                          ),
                                        ),
                                      );
                                  }(),
                                ),
                              ),
                              const SizedBox(width: 6),

                              // Isolated RepaintBoundary Context Ring (smooth horizontal slot morph!)
                              _AnimatedToolbarSlot(
                                visible: showInlineRing,
                                child: _ComposerContextRingButton(
                                  onBeforeOpen: () {
                                    if (_plusOpen) _setPlusOpen(false);
                                    if (_streamModeDeckOpen) _setStreamModeDeckOpen(false);
                                  },
                                ),
                              ),

                              // Compact Stop orb cleanly separated to the LEFT of the Send+Mode group
                              // so tapping Send/Mode NEVER risks an accidental destructive Stop!
                              _AnimatedToolbarSlot(
                                visible: (state.isStreaming || state.isStopping) && hasText,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Tooltip(
                                    message: state.isStopping ? '正在停止生成…' : '停止当前生成',
                                    child: GrassBagSpringTap(
                                      enabled: !state.isStopping,
                                      enablePointerGlow: false,
                                      onTap: () {
                                        if (state.isStopping) return;
                                        HapticFeedback.lightImpact();
                                        _setStreamModeDeckOpen(false);
                                        _flushDraftSync();
                                        ctrl.cancelStreaming();
                                      },
                                      pressedScale: 0.88,
                                      child: GrassBagFresnelGlassSurface(
                                        isCircle: true,
                                        innerWell: true,
                                        interactive: false,
                                        tintColor: t.errSoft,
                                        width: 36,
                                        height: 36,
                                        alignment: Alignment.center,
                                        child: state.isStopping
                                            ? Center(
                                                child: GrassBagActivityIndicator(
                                                  radius: 6.5,
                                                  color: t.err,
                                                ),
                                              )
                                            : Icon(
                                                CupertinoIcons.stop_fill,
                                                size: 13.5,
                                                color: t.err,
                                              ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                              // Attached Steer / Queue / Interrupt mode trigger grouped directly beside Send!
                              _AnimatedToolbarSlot(
                                visible: state.isStreaming && hasText,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 4),
                                  child: Tooltip(
                                    message: '点击选择发送方式（插话/排队/打断）· 长按切换默认',
                                    child: GrassBagSpringTap(
                                      onTap: () {
                                        _setStreamModeDeckOpen(!_streamModeDeckOpen);
                                      },
                                      onLongPress: () {
                                        HapticFeedback.mediumImpact();
                                        final next = state.busyEnterMode == 'steer' ? 'queue' : 'steer';
                                        unawaited(ctrl.setBusyEnterMode(next));
                                        ctrl.showToast(
                                          next == 'steer' ? '默认改为：插话引导' : '默认改为：本轮后排队',
                                          tone: ToastTone.info,
                                        );
                                      },
                                      pressedScale: 0.94,
                                      enablePointerGlow: false,
                                      haptic: true,
                                      child: GrassBagFresnelGlassSurface(
                                          isPill: true,
                                          innerWell: true,
                                          interactive: false,
                                          tintColor: _streamModeDeckOpen
                                              ? t.primary.withValues(alpha: t.isDark ? 0.28 : 0.18)
                                              : t.primarySoft,
                                          height: 36,
                                          padding: EdgeInsets.symmetric(horizontal: tightRow ? 9 : 11),
                                          child: Center(
                                            widthFactor: 1.0,
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (!tightRow) ...[
                                                  Icon(
                                                    state.busyEnterMode == 'steer'
                                                        ? CupertinoIcons.arrow_turn_down_right
                                                        : CupertinoIcons.text_append,
                                                    size: 11.5,
                                                    color: t.primary,
                                                  ),
                                                  const SizedBox(width: 4),
                                                ],
                                                Text(
                                                  state.busyEnterMode == 'steer' ? '插话' : '排队',
                                                  style: TextStyle(
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
                                                    color: t.primary,
                                                  ),
                                                ),
                                                const SizedBox(width: 3),
                                                AnimatedRotation(
                                                  turns: _streamModeDeckOpen ? 0.5 : 0.0,
                                                  duration: GrassBagMotion.duration(
                                                    context,
                                                    const Duration(milliseconds: 180),
                                                  ),
                                                  curve: Curves.easeOutCubic,
                                                  child: Icon(
                                                    CupertinoIcons.chevron_up,
                                                    size: 10.5,
                                                    color: t.primary,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),

                              // Concentric Action Orb (Send / Steer / Queue / Stop / Mic when voice is available)
                              () {
                                final voiceAvailable = state.speechConfigured ||
                                    GrassBagNativeBridge.instance.isAndroidNative;
                                final isStopOrb = (state.isStreaming || state.isStopping) && !hasText;
                                final isFollowUpSend = state.isStreaming && hasText;
                                final isOfflineDraft = !state.isDshConnected && !state.isStreaming;
                                final showPrimarySpinner = _submitting && !isStopOrb;
                                final orbInteractive = !state.isStopping &&
                                    (hasText || state.isStreaming || voiceAvailable);
                                final orbEnabled = isStopOrb
                                    ? !state.isStopping
                                    : (!state.isStopping &&
                                        !_submitting &&
                                        (hasText || voiceAvailable));
                                final primaryActive =
                                    (hasText && !state.isStopping && !isOfflineDraft) ||
                                    showPrimarySpinner;
                                final sendIcon = isFollowUpSend
                                    ? (state.busyEnterMode == 'steer'
                                        ? CupertinoIcons.arrow_turn_down_right
                                        : CupertinoIcons.text_append)
                                    : CupertinoIcons.arrow_up;
                                final orbTooltip = isStopOrb
                                    ? (state.isStopping ? '正在停止生成…' : '停止生成')
                                    : (state.isStopping
                                        ? '正在停止上一轮生成…'
                                        : (isOfflineDraft && hasText
                                            ? '主机未连接 · 点击保留草稿并提示连接'
                                            : (isFollowUpSend
                                                ? (state.busyEnterMode == 'steer' ? '插话发送' : '排队发送')
                                                : (hasText
                                                    ? '发送消息'
                                                    : (voiceAvailable ? '语音输入' : '发送消息')))));
                                final effectiveTier =
                                    resolveEffectiveGlassTier(context, state.glassTier);
                                final orbChild = AnimatedSwitcher(
                                  duration: GrassBagMotion.duration(
                                    context,
                                    const Duration(milliseconds: 200),
                                  ),
                                  switchInCurve: GrassBagMotion.nonOverlappingInCurve,
                                  switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
                                  transitionBuilder: (child, anim) {
                                    final key = child.key;
                                    final isSendKey = key == const ValueKey('send') ||
                                        (key is ValueKey<String> && key.value.startsWith('send-'));
                                    final isLaunchOut =
                                        isSendKey && anim.status == AnimationStatus.reverse;
                                    final scaled = FadeTransition(
                                      opacity: anim,
                                      child: ScaleTransition(
                                        scale: Tween<double>(begin: 0.80, end: 1.0)
                                            .animate(anim),
                                        child: child,
                                      ),
                                    );
                                    if (!isLaunchOut) return scaled;
                                    return SlideTransition(
                                      position: Tween<Offset>(
                                        begin: const Offset(0, -0.35),
                                        end: Offset.zero,
                                      ).animate(anim),
                                      child: scaled,
                                    );
                                  },
                                  child: showPrimarySpinner
                                      ? GrassBagActivityIndicator(
                                          key: const ValueKey('sending'),
                                          radius: 7.5,
                                          color: t.onPrimary,
                                        )
                                      : (isStopOrb && state.isStopping)
                                          ? GrassBagActivityIndicator(
                                              key: const ValueKey('stopping'),
                                              radius: 7.0,
                                              color: t.err,
                                            )
                                          : Icon(
                                              hasText
                                                  ? sendIcon
                                                  : isStopOrb
                                                      ? CupertinoIcons.stop_fill
                                                      : (voiceAvailable
                                                          ? CupertinoIcons.mic_fill
                                                          : CupertinoIcons.arrow_up),
                                              key: ValueKey(
                                                hasText
                                                    ? (isFollowUpSend
                                                        ? 'send-${state.busyEnterMode}'
                                                        : 'send')
                                                    : (isStopOrb
                                                        ? 'stop'
                                                        : (voiceAvailable
                                                            ? 'mic'
                                                            : 'send')),
                                              ),
                                              size: hasText
                                                  ? (isFollowUpSend ? 15.5 : 17)
                                                  : (isStopOrb ? 14 : 16.5),
                                              color: hasText
                                                  ? (isOfflineDraft ? t.warn : t.onPrimary)
                                                  : isStopOrb
                                                      ? t.err
                                                      : (voiceAvailable
                                                          ? t.text
                                                          : t.text3),
                                            ),
                                );
                                void handleOrbTap() {
                                  if (isStopOrb) {
                                    if (state.isStopping) return;
                                    HapticFeedback.lightImpact();
                                    _flushDraftSync();
                                    ctrl.cancelStreaming();
                                  } else if (_submitting || state.isStopping) {
                                    return;
                                  } else if (hasText) {
                                    _submit();
                                  } else if (voiceAvailable) {
                                    _openVoiceInput();
                                  }
                                }
                                final isSolid = effectiveTier == GrassBagGlassTier.solid;
                                Widget buildActionOrbVisual() {
                                  return AnimatedContainer(
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 220),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    width: 36,
                                    height: 36,
                                    decoration: BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: primaryActive
                                            ? [
                                                Color.lerp(t.primaryHi, Colors.white, t.isDark ? 0.10 : 0.14)!,
                                                t.primary,
                                              ]
                                            : (isStopOrb
                                                ? [t.errSoft, t.errSoft]
                                                : (hasText && isOfflineDraft
                                                    ? [t.warnSoft, t.warnSoft]
                                                    : (t.isDark
                                                        ? [
                                                            Colors.white.withValues(alpha: 0.11),
                                                            Colors.white.withValues(alpha: 0.09),
                                                          ]
                                                        : [
                                                            Colors.black.withValues(alpha: 0.06),
                                                            Colors.black.withValues(alpha: 0.05),
                                                          ]))),
                                      ),
                                      shape: BoxShape.circle,
                                      border: isSolid && !primaryActive
                                          ? Border.all(
                                              color: isStopOrb
                                                  ? t.err.withValues(alpha: 0.30)
                                                  : t.sep,
                                              width: 0.65,
                                            )
                                          : null,
                                      boxShadow: primaryActive
                                          ? [
                                              BoxShadow(
                                                color: t.primary.withValues(alpha: t.isDark ? 0.34 : 0.26),
                                                blurRadius: 10,
                                                offset: const Offset(0, 3),
                                              ),
                                            ]
                                          : null,
                                    ),
                                    child: orbChild,
                                  );
                                }
                                final canLongPressOrb = !state.isStopping && !_submitting && !isStopOrb;
                                return Tooltip(
                                  message: hasText ? '$orbTooltip · 长按更多发送方式' : orbTooltip,
                                  child: GrassBagGlassLongPressTrigger(
                                    tier: state.glassTier,
                                    isCircle: true,
                                    enabled: canLongPressOrb,
                                    onWillOpen: () {
                                      if (_plusOpen) _setPlusOpen(false);
                                      if (_streamModeDeckOpen) _setStreamModeDeckOpen(false);
                                    },
                                    menuBuilder: (ctx) => _buildSendOrbLongPressMenu(
                                      ctx,
                                      hasText: hasText,
                                    ),
                                    liftedBuilder: (_) => buildActionOrbVisual(),
                                    child: GrassBagSpringTap(
                                      key: const ValueKey('composer-action-btn'),
                                      enabled: orbEnabled,
                                      enablePointerGlow: false,
                                      pressedScale: orbInteractive ? 0.88 : 1.0,
                                      onTap: handleOrbTap,
                                      child: buildActionOrbVisual(),
                                    ),
                                  ),
                                );
                            }(),
                            ],
                          );
                            },
                          ),
                          ),
                        ],
                      ),
                    ),
                                ),
                              ),
                  ),
                  ),
                ),
                ],
              );
                if (isTightDock && !showExpandedTakeover) {
                  return ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: math.max(80.0, maxDockH)),
                    child: SingleChildScrollView(
                      clipBehavior: Clip.hardEdge,
                      physics: const ClampingScrollPhysics(),
                      child: dockBody,
                    ),
                  );
                }
                return dockBody;
              }(),
            ),
          ],
        );
          },
        ),
      ),
    );
  }
}

/// Zero-overhead RenderProxyBox height reporter so the chat ListView tail spacer and bottom
/// scrim always track the real live composer height (1 line -> 5 lines + attachments + queue).
class _ComposerHeightReporter extends SingleChildRenderObjectWidget {
  const _ComposerHeightReporter({
    required this.onHeightChanged,
    required super.child,
  });

  final ValueChanged<double> onHeightChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderComposerHeightReporter(onHeightChanged);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderComposerHeightReporter renderObject,
  ) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _RenderComposerHeightReporter extends RenderProxyBox {
  _RenderComposerHeightReporter(this.onHeightChanged);

  ValueChanged<double> onHeightChanged;
  double? _lastReported;

  @override
  void performLayout() {
    super.performLayout();
    final h = size.height;
    if (h > 0 && (_lastReported == null || (h - _lastReported!).abs() > 1.0)) {
      _lastReported = h;
      WidgetsBinding.instance.addPostFrameCallback((_) => onHeightChanged(h));
    }
  }
}

class _ContextRingPainter extends CustomPainter {
  const _ContextRingPainter({
    required this.percent,
    required this.trackColor,
    required this.arcColor,
  });

  final double percent;
  final Color trackColor;
  final Color arcColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 1.6;
    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.1;
    canvas.drawCircle(center, radius, trackPaint);

    final arcPaint = Paint()
      ..color = arcColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.1
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      2 * math.pi * percent.clamp(0.03, 1.0),
      false,
      arcPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ContextRingPainter old) =>
      old.percent != percent || old.arcColor != arcColor || old.trackColor != trackColor;
}

class _PlusQuickAction extends StatelessWidget {
  const _PlusQuickAction({
    required this.icon,
    required this.color,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.92,
      enablePointerGlow: false,
      haptic: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagSquircleIcon(
              icon: icon,
              color: color,
              size: 48,
              iconSize: 22,
              filled: true,
            ),
            const SizedBox(height: 6),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: t.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PopoverActionRow extends StatelessWidget {
  const _PopoverActionRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.trailingText,
    required this.onTap,
    this.warnTrailing = false,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String trailingText;
  final VoidCallback onTap;
  final bool warnTrailing;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.98,
      haptic: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9.5),
        child: Row(
          children: [
            GrassBagSquircleIcon(
              icon: icon,
              color: iconColor,
              size: 30,
              iconSize: 15,
            ),
            const SizedBox(width: 10),
            Text(
              title,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: t.text,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                trailingText,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: warnTrailing ? FontWeight.w600 : FontWeight.w400,
                  color: warnTrailing ? t.warn : t.text3,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Icon(
              CupertinoIcons.chevron_right,
              size: 13,
              color: warnTrailing ? t.warn : t.text3,
            ),
          ],
        ),
      ),
    );
  }
}

/// Clean Apple iOS 26 floating '+' action deck positioned directly above the composer
/// (4 luminous translucent quick actions + Preset + Permission + Plan Mode switch — NO WebUI!).
class _PlusDeckContent extends ConsumerWidget {
  const _PlusDeckContent({
    required this.onClose,
    required this.onOpenTerminal,
    this.onOpenVoice,
    this.onTriggerMention,
    this.onTriggerSlash,
  });

  final VoidCallback onClose;
  final VoidCallback onOpenTerminal;
  final VoidCallback? onOpenVoice;
  final VoidCallback? onTriggerMention;
  final VoidCallback? onTriggerSlash;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          activePreset: s.activePreset,
          activePermission: s.activePermission,
          planMode: s.planMode,
          glassTier: s.glassTier,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = slice.activePermission;
    final isMobileCameraCapable = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);

    return Padding(
      // Concentric geometry: outer 30pt − 12px padding = 18pt inner bento & section radius!
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: _PlusQuickAction(
                  icon: CupertinoIcons.photo_fill,
                  color: t.isDark ? const Color(0xFF2578C8) : const Color(0xFF2B7FC3),
                  label: isMobileCameraCapable ? '相册' : '图片',
                  onTap: () {
                    onClose();
                    ctrl.pickComposerAttachment(source: 'gallery');
                  },
                ),
              ),
              if (isMobileCameraCapable) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: _PlusQuickAction(
                    icon: CupertinoIcons.camera_fill,
                    color: t.isDark ? const Color(0xFF5865DF) : const Color(0xFF535EC0),
                    label: '拍照',
                    onTap: () {
                      onClose();
                      ctrl.pickComposerAttachment(source: 'camera');
                    },
                  ),
                ),
              ],
              const SizedBox(width: 8),
              Expanded(
                child: _PlusQuickAction(
                  icon: CupertinoIcons.doc_fill,
                  color: t.isDark ? const Color(0xFF178E68) : const Color(0xFF2D8A7B),
                  label: '文件',
                  onTap: () {
                    onClose();
                    ctrl.pickComposerAttachment(source: 'file');
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _PlusQuickAction(
                  icon: CupertinoIcons.chevron_left_slash_chevron_right,
                  color: t.isDark ? const Color(0xFF475D75) : const Color(0xFF3E5368),
                  label: '终端',
                  onTap: () {
                    onClose();
                    onOpenTerminal();
                  },
                ),
              ),
            ],
          ),
          if (onTriggerMention != null || onTriggerSlash != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                if (onTriggerMention != null)
                  Expanded(
                    child: GrassBagSpringTap(
                      pressedScale: 0.97,
                      enablePointerGlow: false,
                      haptic: true,
                      onTap: onTriggerMention!,
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: 14,
                        innerWell: true,
                        interactive: true,
                        tintColor: t.primarySoft,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(CupertinoIcons.at, size: 14, color: t.primary),
                            const SizedBox(width: 5),
                            Text(
                              '引用文件 / 会话',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: t.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (onTriggerMention != null && onTriggerSlash != null) const SizedBox(width: 8),
                if (onTriggerSlash != null)
                  Expanded(
                    child: GrassBagSpringTap(
                      pressedScale: 0.97,
                      enablePointerGlow: false,
                      haptic: true,
                      onTap: onTriggerSlash!,
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: 14,
                        innerWell: true,
                        interactive: true,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(CupertinoIcons.command, size: 13.5, color: t.text2),
                            const SizedBox(width: 5),
                            Text(
                              '快捷指令 /',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          // Concentric luminous well keeps rows crystal-legible over busy Home cards
          GrassBagSheetSection(
            borderRadius: 18,
            padding: const EdgeInsets.symmetric(vertical: 3),
            children: [
              _PopoverActionRow(
                icon: CupertinoIcons.compass_fill,
                iconColor: t.primary,
                title: '角色预设',
                trailingText: slice.activePreset.name,
                onTap: () {
                  onClose();
                  showPresetSheet(context, ref);
                },
              ),
              Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
              _PopoverActionRow(
                icon: perm.risky
                    ? CupertinoIcons.exclamationmark_shield_fill
                    : (perm.id == 'read-only'
                        ? CupertinoIcons.lock_shield_fill
                        : CupertinoIcons.checkmark_shield_fill),
                iconColor: perm.risky
                    ? t.warn
                    : (perm.id == 'read-only' ? t.text2 : t.ok),
                title: '操作权限',
                trailingText: perm.name,
                warnTrailing: perm.risky,
                onTap: () {
                  onClose();
                  showPermissionSheet(context, ref);
                },
              ),
              if (onOpenVoice != null) ...[
                Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                _PopoverActionRow(
                  icon: CupertinoIcons.mic_fill,
                  iconColor: t.primary,
                  title: '语音输入',
                  trailingText: '听写插入',
                  onTap: () {
                    onClose();
                    onOpenVoice!();
                  },
                ),
              ],
              Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
              Semantics(
                toggled: slice.planMode,
                label: '计划模式',
                hint: '先规划步骤再动手执行',
                child: GrassBagSpringTap(
                  pressedScale: 0.985,
                  enablePointerGlow: false,
                  haptic: true,
                  borderRadius: 12,
                  onTap: () {
                    ctrl.setPlanMode(!slice.planMode);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      children: [
                        GrassBagSquircleIcon(
                          icon: CupertinoIcons.list_bullet_indent,
                          color: t.dusk,
                          size: 30,
                          iconSize: 15,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '计划模式',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                  color: t.text,
                                ),
                              ),
                              Text(
                                '先规划步骤再动手执行',
                                style: TextStyle(fontSize: 11.5, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                        GrassBagGlassSwitch(
                          value: slice.planMode,
                          tier: slice.glassTier,
                          onChanged: ctrl.setPlanMode,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TakeoverPendingSwitcher extends StatelessWidget {
  const _TakeoverPendingSwitcher({
    required this.index,
    required this.count,
    required this.color,
    required this.tintColor,
    this.onCycle,
  });

  final int index;
  final int count;
  final Color color;
  final Color tintColor;
  final void Function(int delta)? onCycle;

  @override
  Widget build(BuildContext context) {
    final safeIdx = index.clamp(0, math.max(0, count - 1));
    final pill = GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      tintColor: tintColor,
      padding: EdgeInsets.symmetric(horizontal: onCycle != null ? 4 : 8, vertical: 2.5),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (onCycle != null)
            GrassBagSpringTap(
              pressedScale: 0.85,
              enablePointerGlow: false,
              haptic: true,
              onTap: () => onCycle!(-1),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Icon(CupertinoIcons.chevron_left, size: 11, color: color),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: AnimatedSwitcher(
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              child: Text(
                '${safeIdx + 1} / $count',
                key: ValueKey('$safeIdx-$count'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: color,
                ),
              ),
            ),
          ),
          if (onCycle != null)
            GrassBagSpringTap(
              pressedScale: 0.85,
              enablePointerGlow: false,
              haptic: true,
              onTap: () => onCycle!(1),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Icon(CupertinoIcons.chevron_right, size: 11, color: color),
              ),
            ),
        ],
      ),
    );
    return Tooltip(
      message: onCycle != null ? '切换待确认事项' : '共 $count 项待确认',
      child: pill,
    );
  }
}

class _ApprovalTakeoverCard extends StatefulWidget {
  const _ApprovalTakeoverCard({
    super.key,
    required this.command,
    required this.toolName,
    this.subagentLabel,
    this.approvablePrefix,
    required this.workspaceName,
    required this.isDirectMode,
    this.pendingCount = 1,
    this.pendingIndex = 0,
    this.onCyclePending,
    this.onCollapse,
    this.maxHeight = 560.0,
    required this.tier,
    required this.onDecision,
    this.onApprovePrefix,
    this.onDenyWithFeedback,
  });

  final String command;
  final String? toolName;
  final String? subagentLabel;
  final String? approvablePrefix;
  final String workspaceName;
  final bool isDirectMode;
  final int pendingCount;
  final int pendingIndex;
  final void Function(int delta)? onCyclePending;
  final VoidCallback? onCollapse;
  final double maxHeight;
  final GrassBagGlassTier tier;
  final Future<bool> Function(String) onDecision;
  final Future<bool> Function(String prefix)? onApprovePrefix;
  final Future<bool> Function(String feedback)? onDenyWithFeedback;

  @override
  State<_ApprovalTakeoverCard> createState() => _ApprovalTakeoverCardState();
}

class _ApprovalTakeoverCardState extends State<_ApprovalTakeoverCard> {
  DateTime _mountedAt = DateTime.now();
  bool _decided = false;
  bool _copied = false;
  bool _showDenyFeedback = false;
  bool _hasFeedbackText = false;
  final TextEditingController _feedbackCtrl = TextEditingController();
  Timer? _copiedResetTimer;

  static final RegExp _dangerCmdPattern = RegExp(
    r'(^|\s)(rm\s+-[a-zA-Z]*[rf]|sudo\s|mkfs|dd\s+if=|shutdown|reboot|chmod\s+777|drop\s+table|truncate\s+table|git\s+reset\s+--hard|git\s+push\s+.*(?:-f|--force)\b)|(?:curl|wget)\s+[^|\n]*\|\s*(?:ba)?sh\b',
    caseSensitive: false,
  );

  @override
  void initState() {
    super.initState();
    _feedbackCtrl.addListener(_onFeedbackChanged);
  }

  void _onFeedbackChanged() {
    final next = _feedbackCtrl.text.trim().isNotEmpty;
    if (next != _hasFeedbackText && mounted) {
      setState(() => _hasFeedbackText = next);
    }
  }

  @override
  void didUpdateWidget(covariant _ApprovalTakeoverCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.command != widget.command || oldWidget.toolName != widget.toolName) {
      _decided = false;
      _copied = false;
      _showDenyFeedback = false;
      _feedbackCtrl.clear();
      _mountedAt = DateTime.now();
    }
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _feedbackCtrl.removeListener(_onFeedbackChanged);
    _feedbackCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleApprovePrefix(String prefix) async {
    if (_decided || widget.onApprovePrefix == null) return;
    if (DateTime.now().difference(_mountedAt).inMilliseconds < 260) return;
    setState(() => _decided = true);
    final ok = await widget.onApprovePrefix!(prefix);
    if (!ok && mounted) {
      setState(() => _decided = false);
    }
  }

  Future<void> _handleDenyWithFeedback() async {
    if (_decided || widget.onDenyWithFeedback == null) return;
    final note = _feedbackCtrl.text.trim();
    if (note.isEmpty) return;
    setState(() => _decided = true);
    final ok = await widget.onDenyWithFeedback!(note);
    if (!ok && mounted) {
      setState(() => _decided = false);
    }
  }

  Future<void> _handleTap(String action) async {
    if (_decided) return;
    // Brief 260ms arming window on ALL actions (including deny!) prevents accidental taps
    // when an approval card slides up over the bottom composer buttons!
    if (DateTime.now().difference(_mountedAt).inMilliseconds < 260) {
      return;
    }
    setState(() => _decided = true);
    final ok = await widget.onDecision(action);
    if (!ok && mounted) {
      setState(() => _decided = false);
    }
  }

  void _copyCommand() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.command)));
    HapticFeedback.selectionClick();
    _copiedResetTimer?.cancel();
    setState(() => _copied = true);
    _copiedResetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  static TextSpan _buildApprovalPreviewSpan(
    String raw, {
    required bool isFileTool,
    required Color baseColor,
    required GrassBagTokens t,
  }) {
    final hasDiffLines = isFileTool ||
        raw.contains('\n+ ') ||
        raw.contains('\n- ') ||
        raw.startsWith('+ ') ||
        raw.startsWith('- ');
    if (!hasDiffLines) {
      return TextSpan(text: raw);
    }
    final lines = raw.split('\n');
    final spans = <InlineSpan>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final suffix = i < lines.length - 1 ? '\n' : '';
      if (line.startsWith('@@')) {
        spans.add(TextSpan(
          text: '$line$suffix',
          style: TextStyle(color: t.primary, fontWeight: FontWeight.w600),
        ));
      } else if (line.startsWith('+') && !line.startsWith('+++')) {
        spans.add(TextSpan(
          text: '$line$suffix',
          style: TextStyle(
            color: t.ok,
            backgroundColor: t.okSoft.withValues(alpha: t.isDark ? 0.34 : 0.48),
          ),
        ));
      } else if (line.startsWith('-') && !line.startsWith('---')) {
        spans.add(TextSpan(
          text: '$line$suffix',
          style: TextStyle(
            color: t.err,
            backgroundColor: t.errSoft.withValues(alpha: t.isDark ? 0.34 : 0.48),
          ),
        ));
      } else if (line.startsWith('目标：')) {
        spans.add(TextSpan(
          text: '$line$suffix',
          style: TextStyle(color: t.text, fontWeight: FontWeight.w600),
        ));
      } else {
        spans.add(TextSpan(text: '$line$suffix', style: TextStyle(color: baseColor)));
      }
    }
    return TextSpan(children: spans);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rawTool = (widget.toolName ?? '').trim();
    final lowerTool = rawTool.toLowerCase();
    final isPhoneTool = lowerTool.startsWith('phone_') ||
        widget.command.trimLeft().toLowerCase().startsWith('phone_');
    final isFileTool = lowerTool.contains('file') ||
        lowerTool.contains('write') ||
        lowerTool.contains('edit') ||
        lowerTool.contains('patch') ||
        lowerTool.contains('delete');
    final isCmdTool = lowerTool.isEmpty ||
        lowerTool.contains('bash') ||
        lowerTool.contains('shell') ||
        lowerTool.contains('cmd') ||
        lowerTool.contains('exec') ||
        lowerTool.contains('terminal');
    final isDangerCmd = !isPhoneTool && _dangerCmdPattern.hasMatch(widget.command);

    final headerTitle = isDangerCmd
        ? '高风险操作授权'
        : (isPhoneTool
            ? '请求操控手机'
            : (isFileTool
                ? '请求修改文件'
                : (isCmdTool ? '请求执行命令' : '请求调用工具')));
    final badgeColor = isDangerCmd
        ? t.err
        : (isPhoneTool
            ? t.primary
            : (isFileTool ? t.dusk : (isCmdTool ? t.warn : t.primary)));
    final badgeIcon = isDangerCmd
        ? CupertinoIcons.exclamationmark_shield_fill
        : (isPhoneTool
            ? CupertinoIcons.device_phone_portrait
            : (isFileTool
                ? CupertinoIcons.doc_text_fill
                : (isCmdTool
                    ? CupertinoIcons.chevron_left_slash_chevron_right
                    : CupertinoIcons.shield_lefthalf_fill)));
    final wellEyebrow = isDangerCmd
        ? '敏感指令 · 请仔细核对'
        : (isPhoneTool
            ? '操控指令预览'
            : (isFileTool ? '文件变更内容' : '即将执行的命令'));

    final showAllowSession = !isPhoneTool && !isDangerCmd;
    final maxCardH = widget.maxHeight;
    final compactCard = maxCardH < 280.0;

    final wellBg = t.isDark
        ? t.codeBg.withValues(alpha: 0.94)
        : Colors.white.withValues(alpha: 0.88);
    final wellBorder = isDangerCmd
        ? t.err.withValues(alpha: t.isDark ? 0.42 : 0.32)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.14)
            : Colors.black.withValues(alpha: 0.08));
    final wellCodeColor = t.codeFg;

    return GlassBackdropGroup(
      enabled: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxCardH),
        child: GrassBagGlass(
          tier: widget.tier,
          borderRadius: 30,
          elevated: true,
          interactiveGlow: false,
          useSheetSettings: true,
          // Concentric geometry: 30pt outer − 14px horizontal padding = 16pt inner command well!
          padding: EdgeInsets.fromLTRB(14, compactCard ? 12 : 16, 14, compactCard ? 12 : 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  GrassBagSquircleIcon(
                    icon: badgeIcon,
                    color: badgeColor,
                    size: 40,
                    iconSize: 19,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          headerTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.25,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 3),
                        if (widget.subagentLabel != null &&
                            widget.subagentLabel!.trim().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              tintColor: t.duskSoft,
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(CupertinoIcons.sparkles, size: 11, color: t.dusk),
                                  const SizedBox(width: 4),
                                  Flexible(
                                    child: Text(
                                      '子代理「${widget.subagentLabel!.trim()}」请求确认',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: t.dusk,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                isPhoneTool
                                    ? '无障碍安全确认'
                                    : (widget.workspaceName.trim().isEmpty
                                        ? '当前工作区'
                                        : '工作区：${widget.workspaceName}'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: t.text3,
                                ),
                              ),
                            ),
                            if (rawTool.isNotEmpty) ...[
                              const SizedBox(width: 7),
                              Flexible(
                                flex: 0,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 150),
                                  child: GrassBagFresnelGlassSurface(
                                    isPill: true,
                                    innerWell: true,
                                    tintColor: badgeColor.withValues(alpha: t.isDark ? 0.18 : 0.11),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7.5,
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      rawTool,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        color: badgeColor,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (widget.pendingCount > 1) ...[
                    const SizedBox(width: 8),
                    _TakeoverPendingSwitcher(
                      index: widget.pendingIndex,
                      count: widget.pendingCount,
                      color: badgeColor,
                      tintColor: badgeColor.withValues(alpha: t.isDark ? 0.20 : 0.12),
                      onCycle: widget.onCyclePending,
                    ),
                  ],
                  if (widget.onCollapse != null) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: '收起查看对话',
                      child: GrassBagSpringTap(
                        onTap: widget.onCollapse!,
                        pressedScale: 0.90,
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.chevron_down, size: 11.5, color: t.text2),
                              const SizedBox(width: 3),
                              Text(
                                '收起',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 14),
              // Adaptive high-contrast command/action preview well (single crisp hairline border, zero double-rim!)
              Flexible(
                child: Container(
                  constraints: const BoxConstraints(maxHeight: 184),
                  decoration: ShapeDecoration(
                    color: wellBg,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: wellBorder, width: 0.8),
                    ),
                    shadows: t.isDark
                        ? null
                        : const [
                            BoxShadow(
                              color: Color(0x0A0E2235),
                              blurRadius: 10,
                              blurStyle: BlurStyle.outer,
                              offset: Offset(0, 2),
                            ),
                          ],
                  ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 8, 7),
                          child: Row(
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(
                                  color: badgeColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  wellEyebrow,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: isDangerCmd ? t.err : t.text3,
                                  ),
                                ),
                              ),
                              GrassBagSpringTap(
                                onTap: _copyCommand,
                                pressedScale: 0.92,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: _copied ? t.okSoft : null,
                                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _copied
                                            ? CupertinoIcons.checkmark_alt
                                            : CupertinoIcons.doc_on_doc,
                                        size: 11,
                                        color: _copied ? t.ok : t.text2,
                                      ),
                                      const SizedBox(width: 3.5),
                                      Text(
                                        _copied ? '已复制' : '复制',
                                        style: TextStyle(
                                          fontSize: 11.0,
                                          fontWeight: FontWeight.w600,
                                          color: _copied ? t.ok : t.text2,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(
                          height: 0.6,
                          thickness: 0.6,
                          color: t.isDark
                              ? Colors.white.withValues(alpha: 0.09)
                              : const Color(0x14132C44),
                        ),
                        Flexible(
                          child: _ScrollableCommandWell(
                            fadeColor: wellBg,
                            child: SelectableText.rich(
                              _buildApprovalPreviewSpan(
                                widget.command,
                                isFileTool: isFileTool,
                                baseColor: wellCodeColor,
                                t: t,
                              ),
                              contextMenuBuilder: buildGrassBagEditableContextMenu,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12.4,
                                height: 1.5,
                                color: wellCodeColor,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              SizedBox(height: compactCard ? 10 : 12),
              if (!compactCard &&
                  ((widget.approvablePrefix != null &&
                          widget.onApprovePrefix != null &&
                          showAllowSession &&
                          !isDangerCmd) ||
                      widget.onDenyWithFeedback != null))
                Padding(
                  padding: const EdgeInsets.only(bottom: 9),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      if (widget.approvablePrefix != null &&
                          widget.onApprovePrefix != null &&
                          showAllowSession &&
                          !isDangerCmd)
                        GrassBagSpringTap(
                          haptic: true,
                          enabled: !_decided,
                          onTap: () {
                            if (_decided) return;
                            unawaited(_handleApprovePrefix(widget.approvablePrefix!));
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            interactive: true,
                            tintColor: t.primarySoft,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(CupertinoIcons.checkmark_seal_fill,
                                    size: 12.5, color: t.primary),
                                const SizedBox(width: 5),
                                Text(
                                  '本会话放行「${widget.approvablePrefix}」前缀',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (widget.onDenyWithFeedback != null)
                        GrassBagSpringTap(
                          haptic: true,
                          enabled: !_decided,
                          onTap: () {
                            if (_decided) return;
                            setState(() => _showDenyFeedback = !_showDenyFeedback);
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            interactive: true,
                            tintColor: _showDenyFeedback ? t.errSoft : t.fill2,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _showDenyFeedback
                                      ? CupertinoIcons.chevron_up
                                      : CupertinoIcons.chat_bubble_text,
                                  size: 12,
                                  color: _showDenyFeedback ? t.err : t.text2,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  _showDenyFeedback ? '收起指导说明' : '拒绝并指导替代方案…',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: _showDenyFeedback ? t.err : t.text2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              if (_showDenyFeedback && widget.onDenyWithFeedback != null) ...[
                GrassBagTextField(
                  controller: _feedbackCtrl,
                  autofocus: true,
                  minLines: 1,
                  maxLines: 3,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_handleDenyWithFeedback()),
                  placeholder: '告诉助手改用什么方案（例如：不要删库，改用软删除标记）…',
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                  insideGlass: true,
                ),
                const SizedBox(height: 9),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '取消',
                        height: 40,
                        tier: widget.tier,
                        insideGlass: true,
                        enabled: !_decided,
                        onTap: () => setState(() => _showDenyFeedback = false),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: GrassBagPrimaryGlassButton(
                        label: _decided ? '发送中…' : '拒绝并发送指导',
                        icon: _decided ? null : CupertinoIcons.arrow_turn_down_right,
                        color: t.err,
                        foregroundColor: Colors.white,
                        height: 40,
                        tier: widget.tier,
                        insideGlass: true,
                        enabled: !_decided && _hasFeedbackText,
                        onTap: (!_decided && _hasFeedbackText)
                            ? () => unawaited(_handleDenyWithFeedback())
                            : null,
                      ),
                    ),
                  ],
                ),
              ] else if (showAllowSession && compactCard)
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '拒绝',
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tier: widget.tier,
                        insideGlass: true,
                        destructive: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('deny')),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '本会话',
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tier: widget.tier,
                        insideGlass: true,
                        accentForeground: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('always')),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: GrassBagPrimaryGlassButton(
                        label: _decided ? '处理中…' : '允许',
                        height: 40,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tier: widget.tier,
                        insideGlass: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('allow')),
                      ),
                    ),
                  ],
                )
              else if (showAllowSession) ...[
                // Tier 1: Unmistakable Full-Width Hero Primary Pill (danger tint on high-risk cmds)
                GrassBagPrimaryGlassButton(
                  label: _decided ? '处理中…' : (isDangerCmd ? '确认执行高风险操作' : '允许本次'),
                  icon: _decided
                      ? null
                      : (isDangerCmd
                          ? CupertinoIcons.exclamationmark_shield_fill
                          : CupertinoIcons.checkmark_shield_fill),
                  color: isDangerCmd ? t.err : null,
                  foregroundColor: isDangerCmd ? Colors.white : null,
                  height: 46,
                  tier: widget.tier,
                  insideGlass: true,
                  enabled: !_decided,
                  onTap: () => unawaited(_handleTap('allow')),
                ),
                const SizedBox(height: 9),
                // Tier 2: Balanced Frosted Secondary Pills (Zero cramped 3-in-a-row!)
                Row(
                  children: [
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '本会话允许',
                        height: 42,
                        tier: widget.tier,
                        insideGlass: true,
                        accentForeground: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('always')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: '拒绝',
                        height: 42,
                        tier: widget.tier,
                        insideGlass: true,
                        destructive: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('deny')),
                      ),
                    ),
                  ],
                ),
              ] else
                Row(
                  children: [
                    Expanded(
                      flex: isDangerCmd ? 3 : 2,
                      child: GrassBagSecondaryGlassButton(
                        label: isDangerCmd ? '取消 / 拒绝' : '拒绝',
                        height: 46,
                        tier: widget.tier,
                        insideGlass: true,
                        destructive: !isDangerCmd,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('deny')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: isDangerCmd ? 2 : 3,
                      child: GrassBagPrimaryGlassButton(
                        label: _decided ? '处理中…' : (isDangerCmd ? '确认执行' : '允许本次'),
                        icon: _decided
                            ? null
                            : (isDangerCmd
                                ? CupertinoIcons.exclamationmark_shield_fill
                                : CupertinoIcons.checkmark_shield_fill),
                        color: isDangerCmd ? t.err : null,
                        foregroundColor: isDangerCmd ? Colors.white : null,
                        height: 46,
                        tier: widget.tier,
                        insideGlass: true,
                        enabled: !_decided,
                        onTap: () => unawaited(_handleTap('allow')),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UserQuestionTakeoverCard extends StatefulWidget {
  const _UserQuestionTakeoverCard({
    super.key,
    required this.question,
    this.pendingCount = 1,
    this.pendingIndex = 0,
    this.onCyclePending,
    this.onCollapse,
    this.initialDraft,
    this.onDraftChanged,
    this.maxHeight = 560.0,
    required this.tier,
    required this.onSubmit,
    required this.onCancel,
  });

  final ActiveUserQuestion question;
  final int pendingCount;
  final int pendingIndex;
  final void Function(int delta)? onCyclePending;
  final VoidCallback? onCollapse;
  final ({Map<String, Set<String>> selected, Map<String, String> custom})? initialDraft;
  final ValueChanged<({Map<String, Set<String>> selected, Map<String, String> custom})>?
      onDraftChanged;
  final double maxHeight;
  final GrassBagGlassTier tier;
  final Future<bool> Function(Object) onSubmit;
  final Future<bool> Function() onCancel;

  @override
  State<_UserQuestionTakeoverCard> createState() => _UserQuestionTakeoverCardState();
}

class _UserQuestionTakeoverCardState extends State<_UserQuestionTakeoverCard> {
  final Map<String, Set<String>> _selectedById = {};
  final Map<String, TextEditingController> _customCtrls = {};
  final Map<String, FocusNode> _focusNodes = {};
  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<int> _answerVersion = ValueNotifier<int>(0);
  late final DateTime _mountedAt = DateTime.now();
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final draft = widget.initialDraft;
    if (draft != null) {
      for (final entry in draft.selected.entries) {
        _selectedById[entry.key] = Set<String>.of(entry.value);
      }
      for (final entry in draft.custom.entries) {
        if (entry.value.isNotEmpty) {
          _customCtrls[entry.key] = TextEditingController(text: entry.value);
        }
      }
    }
  }

  void _emitDraft() {
    final cb = widget.onDraftChanged;
    if (cb == null) return;
    cb((
      selected: {
        for (final entry in _selectedById.entries)
          if (entry.value.isNotEmpty) entry.key: Set<String>.of(entry.value),
      },
      custom: {
        for (final entry in _customCtrls.entries)
          if (entry.value.text.isNotEmpty) entry.key: entry.value.text,
      },
    ));
  }

  Future<void> _handleSkip() async {
    if (_submitting) return;
    if (DateTime.now().difference(_mountedAt).inMilliseconds < 260) {
      return;
    }
    setState(() => _submitting = true);
    final ok = await widget.onCancel();
    if (mounted && !ok) {
      setState(() => _submitting = false);
    }
  }

  List<UserQuestionItem> get _items => widget.question.allQuestions;

  TextEditingController _ctrlFor(String id) =>
      _customCtrls.putIfAbsent(id, () => TextEditingController());

  FocusNode _focusFor(String id) => _focusNodes.putIfAbsent(id, () {
        final node = FocusNode();
        node.addListener(() {
          if (node.hasFocus && mounted) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final ctx = node.context;
              if (ctx != null && ctx.mounted) {
                Scrollable.ensureVisible(
                  ctx,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: 0.72,
                );
              }
            });
          }
        });
        return node;
      });

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _answerVersion.dispose();
    for (final c in _customCtrls.values) {
      c.dispose();
    }
    for (final f in _focusNodes.values) {
      f.dispose();
    }
    super.dispose();
  }

  int get _unansweredCount {
    var missing = 0;
    for (final q in _items) {
      final sel = _selectedById[q.id];
      final free = _customCtrls[q.id]?.text.trim() ?? '';
      if ((sel == null || sel.isEmpty) && free.isEmpty) {
        missing++;
      }
    }
    return missing;
  }

  bool get _canSubmit => _items.isNotEmpty && _unansweredCount == 0 && !_submitting;

  Future<void> _confirm() async {
    if (!_canSubmit) return;
    setState(() => _submitting = true);
    final answers = <Map<String, dynamic>>[];
    for (final q in _items) {
      final sel = _selectedById[q.id]?.toList(growable: false) ?? const <String>[];
      final free = _customCtrls[q.id]?.text.trim() ?? '';
      answers.add({
        'id': q.id,
        'selected': sel,
        if (free.isNotEmpty) 'custom': free,
      });
    }
    final ok = await widget.onSubmit({'answers': answers});
    if (mounted && !ok) {
      setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final items = _items;
    final multiQ = items.length > 1;
    final compactCard = widget.maxHeight < 260.0;
    return GlassBackdropGroup(
      enabled: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        child: GrassBagGlass(
          tier: widget.tier,
          borderRadius: 30,
          elevated: true,
          useSheetSettings: true,
          padding: EdgeInsets.fromLTRB(
            compactCard ? 14 : 18,
            compactCard ? 10 : 16,
            compactCard ? 14 : 18,
            compactCard ? 10 : 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: CupertinoIcons.question_circle_fill,
                    color: t.primary,
                    size: compactCard ? 32 : 38,
                    iconSize: compactCard ? 15.5 : 18,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          multiQ
                              ? '${widget.question.title}（共 ${items.length} 题）'
                              : widget.question.title,
                          maxLines: compactCard ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compactCard ? 14.5 : 15.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.2,
                            color: t.text,
                          ),
                        ),
                        if (widget.question.subagentLabel != null &&
                            widget.question.subagentLabel!.trim().isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            '来自子代理「${widget.question.subagentLabel!.trim()}」',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: t.dusk,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (widget.pendingCount > 1) ...[
                    const SizedBox(width: 8),
                    _TakeoverPendingSwitcher(
                      index: widget.pendingIndex,
                      count: widget.pendingCount,
                      color: t.primary,
                      tintColor: t.primarySoft,
                      onCycle: widget.onCyclePending,
                    ),
                  ],
                  if (widget.onCollapse != null) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: '收起查看对话',
                      child: GrassBagSpringTap(
                        onTap: widget.onCollapse!,
                        pressedScale: 0.90,
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.chevron_down, size: 11.5, color: t.text2),
                              const SizedBox(width: 3),
                              Text(
                                '收起',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              SizedBox(height: compactCard ? 7 : 11),
              Flexible(
                child: RepaintBoundary(
                  child: SingleChildScrollView(
                    controller: _scrollCtrl,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!multiQ && (widget.question.prompt.isNotEmpty || (items.isNotEmpty && items.first.multiSelect))) ...[
                    Text(
                      '${widget.question.prompt}${items.isNotEmpty && items.first.multiSelect ? (widget.question.prompt.isNotEmpty ? '（可多选）' : '可多选') : ''}',
                      style: TextStyle(fontSize: 13, height: 1.48, color: t.text2),
                    ),
                    const SizedBox(height: 10),
                  ],
                  for (var qi = 0; qi < items.length; qi++) ...[
                    if (qi > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Divider(height: 0.6, color: t.sep),
                      ),
                    () {
                      final q = items[qi];
                      final pickedSet = _selectedById.putIfAbsent(q.id, () => <String>{});
                      final ctrl = _ctrlFor(q.id);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (multiQ) ...[
                            Text(
                              '${qi + 1}. ${q.prompt.isNotEmpty ? q.prompt : q.title}${q.multiSelect ? '（可多选）' : ''}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                          if (q.options.isNotEmpty)
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (var i = 0; i < q.options.length; i++)
                                  () {
                                    final opt = q.options[i];
                                    final desc = i < q.optionDescriptions.length
                                        ? q.optionDescriptions[i]
                                        : '';
                                    final picked = pickedSet.contains(opt);
                                    return GrassBagSpringTap(
                                      enablePointerGlow: false,
                                      haptic: true,
                                      onTap: () {
                                        setState(() {
                                          if (q.multiSelect) {
                                            if (!pickedSet.add(opt)) pickedSet.remove(opt);
                                          } else if (pickedSet.contains(opt)) {
                                            pickedSet.remove(opt);
                                          } else {
                                            pickedSet
                                              ..clear()
                                              ..add(opt);
                                            // Symmetric exclusivity for single-select: clear stale custom text
                                            // just as typing clears selected option (honest placeholder explains this).
                                            if (ctrl.text.isNotEmpty) {
                                              ctrl.clear();
                                            }
                                          }
                                        });
                                        _answerVersion.value++;
                                        _emitDraft();
                                      },
                                      child: GrassBagFresnelGlassSurface(
                                        isPill: desc.isEmpty,
                                        borderRadius: 14,
                                        innerWell: !picked,
                                        elevated: picked,
                                        interactive: true,
                                        tintColor: picked ? t.primarySoft : null,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 8.5,
                                        ),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (picked) ...[
                                                  Icon(
                                                    CupertinoIcons.checkmark_alt,
                                                    size: 13,
                                                    color: t.primary,
                                                  ),
                                                  const SizedBox(width: 4),
                                                ],
                                                Flexible(
                                                  child: Text(
                                                    opt,
                                                    style: TextStyle(
                                                      fontSize: 12.5,
                                                      fontWeight: FontWeight.w600,
                                                      color: picked ? t.primary : t.text,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            if (desc.isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                desc,
                                                style: TextStyle(fontSize: 11, color: t.text3),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                    );
                                  }(),
                              ],
                            ),
                          if (q.allowFreeText || q.options.isEmpty) ...[
                            if (q.options.isNotEmpty) const SizedBox(height: 9),
                            GrassBagTextField(
                              controller: ctrl,
                              focusNode: _focusFor(q.id),
                              placeholder: q.options.isEmpty
                                  ? '请输入你的回答…'
                                  : (q.multiSelect ? '或输入其他补充说明…' : '或输入自定义回答（替换上方选项）…'),
                              fontSize: 13,
                              minLines: 1,
                              maxLines: 3,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              insideGlass: true,
                              textInputAction: qi < items.length - 1
                                  ? TextInputAction.next
                                  : TextInputAction.done,
                              onChanged: (val) {
                                if (!q.multiSelect && val.trim().isNotEmpty && pickedSet.isNotEmpty) {
                                  setState(() => pickedSet.clear());
                                }
                                _answerVersion.value++;
                                _emitDraft();
                              },
                              onSubmitted: (_) {
                                if (qi < items.length - 1) {
                                  final nextQ = items[qi + 1];
                                  if (nextQ.allowFreeText || nextQ.options.isEmpty) {
                                    _focusFor(nextQ.id).requestFocus();
                                  }
                                } else if (_canSubmit) {
                                  _confirm();
                                }
                              },
                            ),
                          ],
                        ],
                      );
                    }(),
                  ],
                ],
              ),
            ),
            ),
          ),
          SizedBox(height: compactCard ? 8 : 12),
          Row(
            children: [
              GrassBagSecondaryGlassButton(
                label: '跳过',
                height: compactCard ? 38 : 44,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                tier: widget.tier,
                insideGlass: true,
                enabled: !_submitting,
                onTap: _handleSkip,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ValueListenableBuilder<int>(
                  valueListenable: _answerVersion,
                  builder: (_, __, ___) => GrassBagPrimaryGlassButton(
                    label: _submitting
                        ? '正在提交…'
                        : (_canSubmit
                            ? '提交选择'
                            : (multiQ ? '还有 $_unansweredCount 题未完成（点击定位）' : '请先完成以上选择或输入')),
                    height: compactCard ? 38 : 44,
                    tier: widget.tier,
                    insideGlass: true,
                    enabled: !_submitting && (_canSubmit || multiQ),
                    onTap: _canSubmit
                        ? _confirm
                        : (multiQ
                            ? () {
                                for (final item in _items) {
                                  final hasPicked = (_selectedById[item.id]?.isNotEmpty ?? false);
                                  final hasCustom = (_customCtrls[item.id]?.text.trim().isNotEmpty ?? false);
                                  if (!hasPicked && !hasCustom) {
                                    final node = _focusFor(item.id);
                                    if (item.allowFreeText || item.options.isEmpty) {
                                      node.requestFocus();
                                    } else {
                                      final ctx = node.context;
                                      if (ctx != null && ctx.mounted) {
                                        Scrollable.ensureVisible(
                                          ctx,
                                          duration: const Duration(milliseconds: 220),
                                          curve: Curves.easeOutCubic,
                                          alignment: 0.3,
                                        );
                                      }
                                    }
                                    break;
                                  }
                                }
                              }
                            : null),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
    ),
    );
  }
}

class _CordisRunTakeoverCard extends StatefulWidget {
  const _CordisRunTakeoverCard({
    super.key,
    required this.request,
    this.pendingCount = 1,
    this.pendingIndex = 0,
    this.onCyclePending,
    this.onCollapse,
    this.maxHeight = 560.0,
    required this.tier,
    required this.onDecision,
  });

  final ActiveCordisRunRequest request;
  final int pendingCount;
  final int pendingIndex;
  final void Function(int delta)? onCyclePending;
  final VoidCallback? onCollapse;
  final double maxHeight;
  final GrassBagGlassTier tier;
  final Future<bool> Function(bool) onDecision;

  @override
  State<_CordisRunTakeoverCard> createState() => _CordisRunTakeoverCardState();
}

class _CordisRunTakeoverCardState extends State<_CordisRunTakeoverCard> {
  late final DateTime _mountedAt = DateTime.now();
  bool _decided = false;
  bool _copied = false;

  void _copyPreview() {
    Clipboard.setData(ClipboardData(text: widget.request.codePreview));
    HapticFeedback.selectionClick();
    if (!_copied) {
      setState(() => _copied = true);
      Future<void>.delayed(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _copied = false);
      });
    }
  }

  Future<void> _handleTap(bool allow) async {
    if (_decided) return;
    if (DateTime.now().difference(_mountedAt).inMilliseconds < 260) {
      return;
    }
    setState(() => _decided = true);
    final ok = await widget.onDecision(allow);
    if (!ok && mounted) {
      setState(() => _decided = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final request = widget.request;
    final wellBg = t.isDark
        ? t.codeBg.withValues(alpha: 0.94)
        : Colors.white.withValues(alpha: 0.88);
    final wellCodeColor = t.codeFg;

    return GlassBackdropGroup(
      enabled: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight),
        child: GrassBagGlass(
          tier: widget.tier,
          borderRadius: 30,
          elevated: true,
          useSheetSettings: true,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: CupertinoIcons.cube_box_fill,
                    color: t.dusk,
                    size: 40,
                    iconSize: 19,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '请求运行动态扩展模块',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.25,
                            color: t.text,
                          ),
                        ),
                        if (request.subagentLabel != null &&
                            request.subagentLabel!.trim().isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            '来自子代理「${request.subagentLabel!.trim()}」',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: t.dusk,
                            ),
                          ),
                        ],
                        const SizedBox(height: 3),
                        Text(
                          '${request.pluginName} · ${request.summary.isNotEmpty ? request.summary : '助手按需加载扩展能力以完成任务'}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.text3),
                        ),
                      ],
                    ),
                  ),
                  if (widget.pendingCount > 1) ...[
                    const SizedBox(width: 8),
                    _TakeoverPendingSwitcher(
                      index: widget.pendingIndex,
                      count: widget.pendingCount,
                      color: t.dusk,
                      tintColor: t.duskSoft,
                      onCycle: widget.onCyclePending,
                    ),
                  ],
                  if (widget.onCollapse != null) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: '收起查看对话',
                      child: GrassBagSpringTap(
                        onTap: widget.onCollapse!,
                        pressedScale: 0.90,
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.chevron_down, size: 11.5, color: t.text2),
                              const SizedBox(width: 3),
                              Text(
                                '收起',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: t.text2,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (request.codePreview.isNotEmpty) ...[
                const SizedBox(height: 14),
                Flexible(
                  child: Container(
                    constraints: const BoxConstraints(maxHeight: 164),
                    decoration: ShapeDecoration(
                      color: wellBg,
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(
                          color: t.isDark
                              ? Colors.white.withValues(alpha: 0.14)
                              : Colors.black.withValues(alpha: 0.08),
                          width: 0.8,
                        ),
                      ),
                      shadows: t.isDark
                          ? null
                          : const [
                              BoxShadow(
                                color: Color(0x0A0E2235),
                                blurRadius: 10,
                                blurStyle: BlurStyle.outer,
                                offset: Offset(0, 2),
                              ),
                            ],
                    ),
                      child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 8, 7),
                          child: Row(
                            children: [
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(color: t.dusk, shape: BoxShape.circle),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '待执行动态扩展代码',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: t.text3,
                                  ),
                                ),
                              ),
                              GrassBagSpringTap(
                                onTap: _copyPreview,
                                pressedScale: 0.92,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _copied
                                            ? CupertinoIcons.checkmark_alt
                                            : CupertinoIcons.doc_on_doc,
                                        size: 11,
                                        color: _copied ? t.ok : t.text2,
                                      ),
                                      const SizedBox(width: 3.5),
                                      Text(
                                        _copied ? '已复制' : '复制',
                                        style: TextStyle(
                                          fontSize: 11.0,
                                          fontWeight: FontWeight.w600,
                                          color: _copied ? t.ok : t.text2,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(
                          height: 0.6,
                          thickness: 0.6,
                          color: t.isDark
                              ? Colors.white.withValues(alpha: 0.09)
                              : const Color(0x14132C44),
                        ),
                        Flexible(
                          child: _ScrollableCommandWell(
                            fadeColor: wellBg,
                            child: SelectableText(
                              request.codePreview,
                              contextMenuBuilder: buildGrassBagEditableContextMenu,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                height: 1.48,
                                color: wellCodeColor,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 15),
              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: GrassBagSecondaryGlassButton(
                      label: '拒绝加载',
                      height: 46,
                      tier: widget.tier,
                      insideGlass: true,
                      destructive: true,
                      enabled: !_decided,
                      onTap: () => unawaited(_handleTap(false)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 3,
                    child: GrassBagPrimaryGlassButton(
                      label: _decided ? '处理中…' : '允许运行',
                      icon: _decided ? null : CupertinoIcons.checkmark_shield_fill,
                      height: 46,
                      tier: widget.tier,
                      insideGlass: true,
                      enabled: !_decided,
                      onTap: () => unawaited(_handleTap(true)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Isolated context-pressure ring button so `contextPct` ticks during streaming
/// repaint ONLY this 19×19 ring inside a `RepaintBoundary` and NEVER rebuild `ChatComposerDock`!
class _ComposerContextRingButton extends ConsumerWidget {
  const _ComposerContextRingButton({this.onBeforeOpen});

  final VoidCallback? onBeforeOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          isEmptyChat: s.isEmptyChat,
          contextPct: s.contextPct,
          hasAnyData: s.sessionTelemetry.hasAnyData,
          isCompactingContext: s.isCompactingContext,
          glassTier: s.glassTier,
        ),
      ),
    );
    if (slice.isEmptyChat ||
        (!slice.isCompactingContext && slice.contextPct <= 0 && !slice.hasAnyData)) {
      return const SizedBox.shrink();
    }
    final t = GrassBagTokens.of(context);
    final ctrl = ref.read(appProvider.notifier);
    final pctInt = slice.contextPct;
    Widget buildRingVisual() {
      return GrassBagFresnelGlassSurface(
        isPill: true,
        innerWell: true,
        interactive: true,
        height: 36,
        padding: EdgeInsets.symmetric(horizontal: pctInt >= 65 ? 9 : 8.5),
        tintColor: slice.isCompactingContext
            ? t.primarySoft
            : (pctInt >= 85
                ? t.errSoft
                : (pctInt >= 65 ? t.warnSoft : null)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (slice.isCompactingContext)
              GrassBagActivityIndicator(radius: 7, color: t.primary)
            else if (pctInt <= 0)
              Icon(
                CupertinoIcons.chart_pie,
                size: 15,
                color: t.primary.withValues(alpha: 0.85),
              )
            else
              RepaintBoundary(
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(end: pctInt / 100.0),
                  duration: GrassBagMotion.duration(
                    context,
                    const Duration(milliseconds: 420),
                  ),
                  curve: Curves.easeOutCubic,
                  builder: (context, pct, _) => SizedBox(
                    width: 19,
                    height: 19,
                    child: CustomPaint(
                      painter: _ContextRingPainter(
                        percent: pct,
                        trackColor: t.text3.withValues(alpha: 0.24),
                        arcColor: pctInt >= 85
                            ? t.err
                            : pctInt >= 65
                                ? t.warn
                                : t.primary,
                      ),
                    ),
                  ),
                ),
              ),
            if (pctInt >= 65) ...[
              const SizedBox(width: 4),
              Text(
                '$pctInt%',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: pctInt >= 85 ? t.err : t.warn,
                ),
              ),
            ],
          ],
        ),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Tooltip(
          message: slice.isCompactingContext
              ? '正在精简上下文…'
              : '上下文占用 $pctInt% · 点击查看 · 长按精简与分支',
          child: GrassBagGlassLongPressTrigger(
            key: const ValueKey('composer-context-ring-trigger'),
            tier: slice.glassTier,
            anticipationBorderRadius: 18.0,
            onWillOpen: onBeforeOpen,
            liftedBuilder: (_) => buildRingVisual(),
            menuBuilder: (_) => GrassBagLongPressMenuSpec(
              headerTitle: '上下文占用 $pctInt%',
              headerSubtitle: slice.isCompactingContext
                  ? '正在精简上下文…'
                  : '窗口精简与分支对话',
              preferAbove: true,
              menuWidth: 248.0,
              items: [
                GrassBagContextMenuItem(
                  label: '立即精简上下文',
                  subtitle: '压缩历史轮次以释放窗口空间',
                  icon: CupertinoIcons.arrow_down_right_arrow_up_left,
                  enabled: !slice.isCompactingContext,
                  accentColor: pctInt >= 85 ? t.err : (pctInt >= 65 ? t.warn : t.primary),
                  onTap: () => unawaited(ctrl.compactContext()),
                ),
                GrassBagContextMenuItem(
                  label: '创建分支对话 (Fork)',
                  subtitle: '保留当前上下文开启新分支',
                  icon: CupertinoIcons.arrow_branch,
                  onTap: () => unawaited(ctrl.forkActiveSession()),
                ),
                GrassBagContextMenuItem(
                  label: '查看 Token 明细',
                  icon: CupertinoIcons.chart_pie,
                  dividerBefore: true,
                  onTap: () => showContextSheet(context, ref),
                ),
              ],
            ),
            child: GrassBagSpringTap(
              key: const ValueKey('composer-context-ring-btn'),
              onTap: () {
                onBeforeOpen?.call();
                showContextSheet(context, ref);
              },
              pressedScale: 0.88,
              enablePointerGlow: false,
              haptic: true,
              child: buildRingVisual(),
            ),
          ),
        ),
        const SizedBox(width: 4),
      ],
    );
  }
}

/// Isolated compact Liquid Glass Goal / Live Todo status banner docked cleanly
/// above the composer whenever the active session has an active Goal or live Todos.
class _LiveGoalTodoStrip extends ConsumerWidget {
  const _LiveGoalTodoStrip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          isEmptyChat: s.isEmptyChat,
          goals: s.goals,
          todos: s.todos,
          glassTier: s.glassTier,
        ),
      ),
    );
    if (slice.isEmptyChat) return const SizedBox.shrink();
    final activeGoal = slice.goals.where((g) => !g.isCompleted).firstOrNull;
    final todos = slice.todos;
    if (activeGoal == null && todos.isEmpty) return const SizedBox.shrink();

    final t = GrassBagTokens.of(context);
    final ctrl = ref.read(appProvider.notifier);
    final doneCount = todos.where((e) => e.done).length;
    final activeTodo = todos.where((e) => e.active && !e.done).firstOrNull;

    void openQuickSheet() {
      showGrassBagSheet<void>(
        context,
        title: activeGoal != null ? '长期目标与待办' : '当前任务待办',
        subtitle: activeGoal != null
            ? activeGoal.statusLabel
            : '已完成 $doneCount / ${todos.length}',
        icon: CupertinoIcons.flag_fill,
        bodyBuilder: (ctx) => Consumer(
          builder: (ctx, sheetRef, _) {
            final st = GrassBagTokens.of(ctx);
            final s = sheetRef.watch(
              appProvider.select(
                (st) => (
                  goals: st.goals,
                  todos: st.todos,
                  glassTier: st.glassTier,
                ),
              ),
            );
            final c = sheetRef.read(appProvider.notifier);
            final curGoal = s.goals.where((g) => !g.isCompleted).firstOrNull;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (curGoal != null) ...[
                  GrassBagSheetSection(
                    padding: const EdgeInsets.all(13),
                    children: [
                      Row(
                        children: [
                          Icon(
                            CupertinoIcons.flag_fill,
                            size: 16,
                            color: curGoal.isBlocked
                                ? st.err
                                : (curGoal.isPaused || curGoal.isDisarmed ? st.warn : st.primary),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              curGoal.title,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: st.text),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            curGoal.statusLabel,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: curGoal.isBlocked
                                  ? st.err
                                  : (curGoal.isPaused || curGoal.isDisarmed ? st.warn : st.primary),
                            ),
                          ),
                        ],
                      ),
                      if (curGoal.criteria.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(curGoal.criteria, style: TextStyle(fontSize: 12, color: st.text2)),
                      ],
                      if (curGoal.isBlocked && curGoal.blockedReasonMessage?.isNotEmpty == true) ...[
                        const SizedBox(height: 8),
                        GrassBagStatusBanner(
                          tone: GrassBagBannerTone.warn,
                          borderRadius: 12,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          message: curGoal.blockedReasonMessage!,
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: GrassBagSecondaryGlassButton(
                              label: curGoal.isArmed ? '暂停目标' : '恢复执行',
                              height: 36,
                              tier: s.glassTier,
                              insideGlass: true,
                              accentForeground: !curGoal.isArmed,
                              onTap: () => c.updateGoalStatus(
                                curGoal.id,
                                curGoal.isArmed ? 'paused' : 'active',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: GrassBagPrimaryGlassButton(
                              label: '标记达成',
                              height: 36,
                              tier: s.glassTier,
                              insideGlass: true,
                              onTap: () {
                                c.updateGoalStatus(curGoal.id, 'completed');
                                Navigator.of(ctx).pop();
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (s.todos.isNotEmpty) const SizedBox(height: 12),
                ],
                if (s.todos.isNotEmpty)
                  GrassBagSheetSection(
                    header: '执行待办（${s.todos.where((e) => e.done).length}/${s.todos.length}）',
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    children: [
                      for (final td in s.todos)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4.5),
                          child: Row(
                            children: [
                              if (td.active && !td.done)
                                SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: Center(child: GrassBagActivityIndicator(radius: 6, color: st.primary)),
                                )
                              else
                                Icon(
                                  td.done ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.circle,
                                  size: 16,
                                  color: td.done ? st.ok : st.text3,
                                ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  td.title,
                                  style: TextStyle(
                                    fontSize: 13,
                                    decoration: td.done ? TextDecoration.lineThrough : null,
                                    color: td.done ? st.text3 : (td.active ? st.primary : st.text),
                                    fontWeight: td.active ? FontWeight.w600 : FontWeight.w400,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
              ],
            );
          },
        ),
      );
    }

    final Color accentCol;
    if (activeGoal != null) {
      accentCol = activeGoal.isBlocked
          ? t.err
          : (activeGoal.isPaused || activeGoal.isDisarmed ? t.warn : t.primary);
    } else {
      accentCol = activeTodo != null ? t.primary : t.ok;
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
      child: GrassBagGlass(
        tier: slice.glassTier,
        borderRadius: 18,
        elevated: true,
        useCardQuality: false,
        interactiveGlow: true,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: GrassBagSpringTap(
                onTap: openQuickSheet,
                pressedScale: 0.985,
                borderRadius: 14,
                haptic: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2.5),
                  child: Row(
                    children: [
                      if (activeGoal != null)
                        Icon(CupertinoIcons.flag_fill, size: 14, color: accentCol)
                      else if (activeTodo != null)
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: Center(child: GrassBagActivityIndicator(radius: 6, color: accentCol)),
                        )
                      else
                        Icon(CupertinoIcons.checkmark_circle_fill, size: 14, color: accentCol),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          activeGoal != null
                              ? activeGoal.title
                              : (activeTodo != null
                                  ? activeTodo.title
                                  : '待办清单 · 已完成 $doneCount/${todos.length}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        tintColor: accentCol.withValues(alpha: t.isDark ? 0.22 : 0.12),
                        padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                        child: Text(
                          activeGoal != null
                              ? activeGoal.statusLabel
                              : '$doneCount/${todos.length}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: accentCol,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (activeGoal != null) ...[
              const SizedBox(width: 2),
              Tooltip(
                message: activeGoal.isArmed ? '暂停目标' : '继续目标',
                excludeFromSemantics: true,
                child: Semantics(
                  button: true,
                  label: activeGoal.isArmed ? '暂停目标' : '继续目标',
                  child: GrassBagSpringTap(
                    onTap: () => ctrl.updateGoalStatus(
                      activeGoal.id,
                      activeGoal.isArmed ? 'paused' : 'active',
                    ),
                    pressedScale: 0.90,
                    haptic: true,
                    child: SizedBox(
                      width: 36,
                      height: 36,
                      child: Center(
                        child: Icon(
                          activeGoal.isArmed ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                          size: 14,
                          color: accentCol,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Smooth horizontal spring/ease slot for transient composer toolbar controls
/// (Context Ring, companion Stop orb, Steer/Queue trigger).
class _AnimatedToolbarSlot extends StatelessWidget {
  const _AnimatedToolbarSlot({
    required this.visible,
    required this.child,
  });

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dur = GrassBagMotion.duration(context, const Duration(milliseconds: 190));
    return AnimatedSize(
      duration: dur,
      curve: Curves.easeOutCubic,
      alignment: Alignment.centerRight,
      child: AnimatedSwitcher(
        duration: dur,
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (w, anim) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.80, end: 1.0).animate(anim),
            child: w,
          ),
        ),
        child: visible
            ? KeyedSubtree(key: const ValueKey('toolbar-slot-on'), child: child)
            : const SizedBox.shrink(key: ValueKey('toolbar-slot-off')),
      ),
    );
  }
}

/// Stateful slide + Liquid Glass materialize transition owning & disposing its [CurvedAnimation]
/// cleanly so AnimatedSwitcher popovers never double-curve or leak listeners.
class _ComposerSlideMaterialize extends StatefulWidget {
  const _ComposerSlideMaterialize({
    required this.animation,
    required this.tier,
    required this.beginOffset,
    required this.scaleFrom,
    required this.contentSigma,
    required this.child,
    this.alignment = Alignment.bottomCenter,
  });

  final Animation<double> animation;
  final GrassBagGlassTier tier;
  final Offset beginOffset;
  final double scaleFrom;
  final double contentSigma;
  final Widget child;
  final Alignment alignment;

  @override
  State<_ComposerSlideMaterialize> createState() =>
      _ComposerSlideMaterializeState();
}

class _ComposerSlideMaterializeState extends State<_ComposerSlideMaterialize> {
  late CurvedAnimation _slideCurve;
  late Animation<Offset> _slideAnim;

  void _initCurve() {
    _slideCurve = CurvedAnimation(
      parent: widget.animation,
      curve: const Cubic(0.18, 1.0, 0.30, 1.0),
      reverseCurve: Curves.easeInCubic,
    );
    _slideAnim = Tween<Offset>(
      begin: widget.beginOffset,
      end: Offset.zero,
    ).animate(_slideCurve);
  }

  @override
  void initState() {
    super.initState();
    _initCurve();
  }

  @override
  void didUpdateWidget(covariant _ComposerSlideMaterialize oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _slideCurve.dispose();
      _initCurve();
    } else if (oldWidget.beginOffset != widget.beginOffset) {
      _slideAnim = Tween<Offset>(
        begin: widget.beginOffset,
        end: Offset.zero,
      ).animate(_slideCurve);
    }
  }

  @override
  void dispose() {
    _slideCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final materialized = GrassBagMaterializeTransition(
      animation: widget.animation,
      tier: widget.tier,
      alignment: widget.alignment,
      scaleFrom: reduceMotion ? 1.0 : widget.scaleFrom,
      contentSigma: 0.0,
      child: widget.child,
    );
    if (reduceMotion) return materialized;
    return SlideTransition(
      position: _slideAnim,
      child: materialized,
    );
  }
}

class _EditQueuedMessageSheetBody extends ConsumerStatefulWidget {
  const _EditQueuedMessageSheetBody({required this.item});

  final QueuedMessageItem item;

  @override
  ConsumerState<_EditQueuedMessageSheetBody> createState() => _EditQueuedMessageSheetBodyState();
}

class _EditQueuedMessageSheetBodyState extends ConsumerState<_EditQueuedMessageSheetBody> {
  late final TextEditingController _editCtrl = TextEditingController(text: widget.item.text);

  void _save() {
    final next = _editCtrl.text.trim();
    if (next.isEmpty) {
      ref.read(appProvider.notifier).showToast('内容不能为空', tone: ToastTone.warn);
      return;
    }
    Navigator.of(context).pop();
    unawaited(ref.read(appProvider.notifier).editQueuedMessage(widget.item.id, next));
  }

  @override
  void dispose() {
    _editCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    return Focus(
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
            (HardwareKeyboard.instance.isMetaPressed ||
                HardwareKeyboard.instance.isControlPressed)) {
          _save();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagTextField(
            controller: _editCtrl,
            placeholder: '输入新的消息内容…',
            maxLines: 4,
            minLines: 2,
            insideGlass: true,
            autofocus: true,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              GrassBagSecondaryGlassButton(
                label: '收回',
                height: 40,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Navigator.of(context).pop();
                  unawaited(ref.read(appProvider.notifier).recallQueuedMessage(widget.item.id));
                },
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '取消',
                  height: 40,
                  tier: tier,
                  insideGlass: true,
                  onTap: () => Navigator.of(context).pop(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: '保存修改',
                  height: 40,
                  tier: tier,
                  insideGlass: true,
                  onTap: _save,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
        ],
      ),
    );
  }
}

/// Scrollable approval command well that renders a soft bottom fade gradient whenever
/// command arguments extend below the fold so users never miss truncated tail parameters.
class _ScrollableCommandWell extends StatefulWidget {
  const _ScrollableCommandWell({
    required this.fadeColor,
    required this.child,
  });

  final Color fadeColor;
  final Widget child;

  @override
  State<_ScrollableCommandWell> createState() => _ScrollableCommandWellState();
}

class _ScrollableCommandWellState extends State<_ScrollableCommandWell> {
  final ValueNotifier<bool> _hasMoreBelow = ValueNotifier<bool>(false);

  void _sync(ScrollMetrics m) {
    final next = m.maxScrollExtent > 2.0 && m.pixels < m.maxScrollExtent - 2.0;
    if (_hasMoreBelow.value != next) _hasMoreBelow.value = next;
  }

  @override
  void dispose() {
    _hasMoreBelow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (n) {
            _sync(n.metrics);
            return false;
          },
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              _sync(n.metrics);
              return false;
            },
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(13, 10, 13, 11),
              child: widget.child,
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: 22,
          child: IgnorePointer(
            child: ValueListenableBuilder<bool>(
              valueListenable: _hasMoreBelow,
              builder: (_, show, __) {
                if (!show) return const SizedBox.shrink();
                return DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        widget.fadeColor.withValues(alpha: 0.0),
                        widget.fadeColor.withValues(alpha: 0.92),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// Interactive row inside the Kyant0 Liquid Glass Steer / Queue / Interrupt deck.
class _BusyDefaultModeSwitch extends StatelessWidget {
  const _BusyDefaultModeSwitch({
    required this.activeMode,
    required this.onSelect,
  });

  final String activeMode;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    Widget chip(String mode, String label) {
      final selected = (mode == 'steer') ? activeMode == 'steer' : activeMode != 'steer';
      return GrassBagSpringTap(
        key: ValueKey('busy-default-$mode'),
        pressedScale: 0.94,
        enablePointerGlow: false,
        onTap: () => onSelect(mode),
        child: AnimatedContainer(
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: ShapeDecoration(
            color: selected ? t.primarySoft : Colors.transparent,
            shape: StadiumBorder(
              side: selected
                  ? BorderSide(color: t.primary.withValues(alpha: 0.30), width: 0.6)
                  : BorderSide.none,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? t.primary : t.text3,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: ShapeDecoration(
        color: t.isDark
            ? Colors.white.withValues(alpha: 0.06)
            : Colors.black.withValues(alpha: 0.045),
        shape: const StadiumBorder(),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          chip('queue', '排队'),
          chip('steer', '插话'),
        ],
      ),
    );
  }
}

class _StreamSendModeRow extends StatelessWidget {
  const _StreamSendModeRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.isDefault = false,
    this.destructive = false,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool isDefault;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.975,
      enablePointerGlow: false,
      haptic: true,
      borderRadius: 14,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(
          children: [
            GrassBagSquircleIcon(
              icon: icon,
              color: iconColor,
              size: 30,
              iconSize: 15,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: destructive ? t.err : t.text,
                        ),
                      ),
                      if (isDefault) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: t.primarySoft,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '默认',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 1.5),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: destructive ? t.err.withValues(alpha: 0.80) : t.text3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InteractivePlanApprovalSheetBody extends StatefulWidget {
  const _InteractivePlanApprovalSheetBody({
    required this.canApproveNow,
    required this.parsedSteps,
    required this.tier,
    required this.onApproveExecute,
    required this.onExitOnly,
  });

  final bool canApproveNow;
  final List<String> parsedSteps;
  final GrassBagGlassTier tier;
  final ValueChanged<String> onApproveExecute;
  final VoidCallback onExitOnly;

  @override
  State<_InteractivePlanApprovalSheetBody> createState() =>
      _InteractivePlanApprovalSheetBodyState();
}

class _InteractivePlanApprovalSheetBodyState extends State<_InteractivePlanApprovalSheetBody> {
  late final List<bool> _checked = List<bool>.filled(widget.parsedSteps.length, true);
  final TextEditingController _noteCtrl = TextEditingController();

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  int get _checkedCount => _checked.where((v) => v).length;

  String _buildExecutionPrompt() {
    final steps = widget.parsedSteps;
    final note = _noteCtrl.text.trim();
    if (steps.isEmpty) {
      if (note.isEmpty) return '请按上述方案开始执行。';
      return '请按上述方案开始执行，并注意以下补充要求：\n$note';
    }
    final allChecked = _checkedCount == steps.length;
    if (allChecked && note.isEmpty) {
      return '请按上述方案全部步骤开始执行。';
    }
    final buf = StringBuffer();
    if (allChecked) {
      buf.writeln('请按上述方案全部步骤开始执行。');
    } else {
      buf.writeln('请按以下审阅筛选后的计划步骤执行：');
      for (var i = 0; i < steps.length; i++) {
        if (_checked[i]) {
          buf.writeln('- [执行] ${i + 1}. ${steps[i]}');
        }
      }
      final skipped = <String>[
        for (var i = 0; i < steps.length; i++)
          if (!_checked[i]) '${i + 1}. ${steps[i]}',
      ];
      if (skipped.isNotEmpty) {
        buf.writeln('\n本次暂不执行以下步骤（请跳过）：');
        for (final s in skipped) {
          buf.writeln('- [跳过] $s');
        }
      }
    }
    if (note.isNotEmpty) {
      buf.writeln('\n补充微调要求：\n$note');
    }
    return buf.toString().trim();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final steps = widget.parsedSteps;
    final checkedCount = _checkedCount;
    final canRun = widget.canApproveNow && (steps.isEmpty || checkedCount > 0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.canApproveNow && steps.isNotEmpty) ...[
          Row(
            children: [
              Text(
                '方案步骤（已选 $checkedCount / ${steps.length}）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: t.text2,
                ),
              ),
              const Spacer(),
              GrassBagSpringTap(
                haptic: true,
                onTap: () {
                  final target = checkedCount < steps.length;
                  setState(() {
                    for (var i = 0; i < _checked.length; i++) {
                      _checked[i] = target;
                    }
                  });
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Text(
                    checkedCount < steps.length ? '全选步骤' : '取消全选',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.primary,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 210),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < steps.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    GrassBagSpringTap(
                      haptic: true,
                      onTap: () => setState(() => _checked[i] = !_checked[i]),
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: 12,
                        innerWell: true,
                        tintColor: _checked[i] ? t.primarySoft : t.fill1,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Icon(
                                _checked[i]
                                    ? CupertinoIcons.checkmark_circle_fill
                                    : CupertinoIcons.circle,
                                size: 16.5,
                                color: _checked[i] ? t.primary : t.text3,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '${i + 1}. ${steps[i]}',
                                style: TextStyle(
                                  fontSize: 12.8,
                                  height: 1.38,
                                  fontWeight:
                                      _checked[i] ? FontWeight.w600 : FontWeight.w400,
                                  color: _checked[i] ? t.text : t.text3,
                                  decoration:
                                      _checked[i] ? null : TextDecoration.lineThrough,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],
        if (widget.canApproveNow) ...[
          GrassBagTextField(
            controller: _noteCtrl,
            minLines: 1,
            maxLines: 3,
            placeholder: '补充微调要求（可选，如：先保留旧接口兼容）…',
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            insideGlass: true,
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            label: steps.isEmpty
                ? '批准方案并开始执行'
                : '批准所选步骤并执行 ($checkedCount/${steps.length})',
            icon: CupertinoIcons.play_arrow_solid,
            height: 44,
            tier: widget.tier,
            insideGlass: true,
            enabled: canRun,
            onTap: canRun ? () => widget.onApproveExecute(_buildExecutionPrompt()) : null,
          ),
          const SizedBox(height: 10),
        ],
        GrassBagSecondaryGlassButton(
          label: '仅退出计划模式',
          icon: CupertinoIcons.xmark,
          height: 42,
          tier: widget.tier,
          insideGlass: true,
          onTap: widget.onExitOnly,
        ),
      ],
    );
  }
}
