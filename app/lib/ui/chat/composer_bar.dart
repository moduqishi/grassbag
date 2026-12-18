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
import '../../state/approval_policy.dart';
import '../../state/draft_save_status.dart';
import '../common/approval_actions.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/file_preview_sheet.dart';
import '../common/grassbag_sheets.dart';
import '../common/temporary_attachment_image.dart';
import '../common/preview_highlight_utils.dart';
import 'chat_project_picker.dart';
import 'composer_draft_warning.dart';
import 'composer_plus_android.dart';
import 'composer_queue.dart';

final RegExp _toolFilePathExtractRe = RegExp(
  r"""(?:^|[\s`'"(])([a-zA-Z0-9_./-]+\.[a-zA-Z0-9]{1,8})(?:$|[\s`'")\],:])""",
);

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

/// Immutable descriptor for an atomic inline reference block (`@file`, `@file:L10-L25`,
/// `@folder/`, or `@session:<id>`) rendered as an indivisible capsule inside the composer.
@immutable
class ComposerInlineToken {
  const ComposerInlineToken({
    required this.kind,
    required this.path,
    this.label,
  });

  final String kind; // 'file' | 'folder' | 'session'
  final String path;
  final String? label;

  static ({String filePath, int? startLine, int? endLine}) parseFileLineAnchor(String rawPath) {
    final trimmed = rawPath.trim();
    final m = RegExp(
      r'^(.+?)(?::[lL]?(\d+)(?:-[lL]?(\d+))?|#[lL](\d+)(?:-[lL]?(\d+))?)$',
    ).firstMatch(trimmed);
    if (m != null) {
      final p = (m.group(1) ?? trimmed).trim();
      final sStr = m.group(2) ?? m.group(4);
      final eStr = m.group(3) ?? m.group(5);
      final s = sStr != null ? int.tryParse(sStr) : null;
      final e = eStr != null ? int.tryParse(eStr) : null;
      if (p.isNotEmpty && s != null && s > 0) {
        return (filePath: p, startLine: s, endLine: (e != null && e >= s) ? e : s);
      }
    }
    return (filePath: trimmed, startLine: null, endLine: null);
  }

  bool get isSession => kind == 'session' || path.trim().startsWith('session:');

  bool get isFolder =>
      !isSession && (kind == 'folder' || (path.trim().endsWith('/') && path.trim().length > 1));

  String get normalizedKind => isSession ? 'session' : (isFolder ? 'folder' : 'file');

  String get cleanFilePath {
    final trimmed = path.trim();
    if (isSession) {
      return trimmed.replaceFirst(RegExp(r'^session:'), '');
    }
    if (isFolder) {
      return trimmed.endsWith('/') ? trimmed : '$trimmed/';
    }
    return parseFileLineAnchor(trimmed).filePath;
  }

  int? get startLine => (isSession || isFolder) ? null : parseFileLineAnchor(path).startLine;

  int? get endLine => (isSession || isFolder) ? null : parseFileLineAnchor(path).endLine;

  String get lineBadge {
    final s = startLine;
    if (s == null) return '';
    final e = endLine;
    return (e != null && e > s) ? 'L$s-$e' : 'L$s';
  }

  String get canonicalPath {
    if (isSession) return 'session:$cleanFilePath';
    if (isFolder) return cleanFilePath;
    final s = startLine;
    if (s != null) {
      final e = endLine;
      return (e != null && e > s) ? '$cleanFilePath:L$s-L$e' : '$cleanFilePath:L$s';
    }
    return cleanFilePath;
  }

  String get baseName {
    if (isSession) {
      final lbl = label?.trim() ?? '';
      return lbl.isNotEmpty ? lbl : cleanFilePath;
    }
    if (isFolder) {
      final noTrail = cleanFilePath.endsWith('/')
          ? cleanFilePath.substring(0, cleanFilePath.length - 1)
          : cleanFilePath;
      final segs = noTrail.split('/').where((s) => s.isNotEmpty).toList(growable: false);
      return segs.isNotEmpty ? '${segs.last}/' : cleanFilePath;
    }
    final lbl = label?.trim() ?? '';
    if (lbl.isNotEmpty && !lbl.contains('/')) {
      return parseFileLineAnchor(lbl).filePath;
    }
    final segs = cleanFilePath.split('/').where((s) => s.isNotEmpty).toList(growable: false);
    return segs.isNotEmpty ? segs.last : cleanFilePath;
  }

  String get parentFolderSegment {
    if (isSession) return '';
    final raw = isFolder && cleanFilePath.endsWith('/')
        ? cleanFilePath.substring(0, cleanFilePath.length - 1)
        : cleanFilePath;
    final segs = raw.split('/').where((s) => s.isNotEmpty).toList(growable: false);
    return segs.length >= 2 ? segs[segs.length - 2] : '';
  }

  String get serializedToken => isSession ? '@session:$cleanFilePath' : '@$canonicalPath';

  String get canonicalKey => '$normalizedKind::$canonicalPath::${label?.trim() ?? ''}';

  ComposerInlineToken withLineRange(int? start, int? end) {
    if (isSession || isFolder) return this;
    final nextPath = (start != null && start > 0)
        ? ((end != null && end > start) ? '$cleanFilePath:L$start-L$end' : '$cleanFilePath:L$start')
        : cleanFilePath;
    return ComposerInlineToken(
      kind: 'file',
      path: nextPath,
      label: label,
    );
  }

  Map<String, dynamic> toReferenceMap() => <String, dynamic>{
        'kind': normalizedKind,
        'path': canonicalPath,
        if (label != null && label!.trim().isNotEmpty) 'label': label!.trim(),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ComposerInlineToken &&
          other.normalizedKind == normalizedKind &&
          other.canonicalPath == canonicalPath &&
          (other.label ?? '') == (label ?? ''));

  @override
  int get hashCode => Object.hash(normalizedKind, canonicalPath, label ?? '');
}

/// Sleek Apple Liquid Glass / Cursor-grade inline atomic reference pill rendered inside
/// [GrassBagComposerTextController.buildTextSpan] via [WidgetSpan].
class _InlineComposerReferencePill extends StatelessWidget {
  const _InlineComposerReferencePill({
    super.key,
    required this.token,
    this.showParentFolder = false,
    this.selected = false,
    this.onTap,
    this.onRemove,
  });

  final ComposerInlineToken token;
  final bool showParentFolder;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSess = token.isSession;
    final isFolder = token.isFolder;
    final accent = isSess ? t.dusk : (isFolder ? t.ok : t.primary);
    final fg = isSess
        ? t.dusk
        : (isFolder ? t.ok : (t.isDark ? t.primaryHi : t.primary));
    final bgStart = accent.withValues(
      alpha: selected ? (t.isDark ? 0.38 : 0.24) : (t.isDark ? 0.22 : 0.13),
    );
    final bgEnd = accent.withValues(
      alpha: selected ? (t.isDark ? 0.26 : 0.16) : (t.isDark ? 0.12 : 0.065),
    );
    final borderColor = accent.withValues(
      alpha: selected ? (t.isDark ? 0.85 : 0.72) : (t.isDark ? 0.38 : 0.26),
    );
    final parent = showParentFolder ? token.parentFolderSegment : '';
    final lineBadge = token.lineBadge;
    final icon = isSess
        ? CupertinoIcons.chat_bubble_text_fill
        : (isFolder ? CupertinoIcons.folder_fill : previewFileIcon(token.cleanFilePath));

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2.0, vertical: 0.5),
      child: Semantics(
        button: true,
        label:
            '已引用 ${token.baseName}${lineBadge.isNotEmpty ? ' $lineBadge' : ''}',
        child: DecoratedBox(
          decoration: ShapeDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [bgStart, bgEnd],
            ),
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(9.5),
              side: BorderSide(
                color: borderColor,
                width: selected ? 1.15 : 0.6,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(7.0, 2.2, onRemove != null ? 2.5 : 7.0, 2.2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 12.0, color: fg),
                      const SizedBox(width: 4.0),
                      if (parent.isNotEmpty)
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 68),
                          child: Text(
                            '$parent/',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.2,
                              height: 1.2,
                              fontWeight: FontWeight.w500,
                              color: fg.withValues(alpha: 0.72),
                            ),
                          ),
                        ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 148),
                        child: Text(
                          token.baseName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: isSess ? null : 'monospace',
                            fontSize: 12.0,
                            height: 1.22,
                            fontWeight: FontWeight.w600,
                            color: fg,
                          ),
                        ),
                      ),
                      if (lineBadge.isNotEmpty) ...[
                        const SizedBox(width: 4.5),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5.0, vertical: 1.0),
                          decoration: ShapeDecoration(
                            color: accent.withValues(alpha: t.isDark ? 0.28 : 0.15),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(5.5),
                              side: BorderSide(
                                color: accent.withValues(alpha: t.isDark ? 0.34 : 0.22),
                                width: 0.5,
                              ),
                            ),
                          ),
                          child: Text(
                            lineBadge,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10.0,
                              height: 1.15,
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: fg,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (onRemove != null)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onRemove,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(2.5, 2.5, 5.5, 2.5),
                    child: Icon(
                      CupertinoIcons.xmark,
                      size: 10.2,
                      color: fg.withValues(alpha: 0.80),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Flagship composer [TextEditingController] supporting:
/// 1. True atomic 1-code-unit inline reference capsules (`WidgetSpan` backed by BMP PUA
///    sentinels `0xE100..0xE8FF`) — impossible to split mid-filename or half-delete!
/// 2. Soft syntax highlighting for leading `/commands`, unhydrated `@mentions`, and `` `code` ``.
/// 3. Lossless CJK IME composing underline preservation & round-trip wire/draft serialization.
class GrassBagComposerTextController extends TextEditingController {
  GrassBagComposerTextController({String? text}) : super() {
    if (text != null && text.isNotEmpty) {
      final hydrated = hydrateSerializedString(text);
      value = TextEditingValue(
        text: hydrated,
        selection: TextSelection.collapsed(offset: hydrated.length),
      );
    }
  }

  static const int kTokenBaseCodeUnit = 0xE100;
  static const int kTokenMaxCodeUnit = 0xE8FF;

  static bool isInlineTokenCodeUnit(int cu) =>
      cu >= kTokenBaseCodeUnit && cu <= kTokenMaxCodeUnit;

  static bool containsInlineToken(String s) {
    for (var i = 0; i < s.length; i++) {
      if (isInlineTokenCodeUnit(s.codeUnitAt(i))) return true;
    }
    return false;
  }

  static const Set<String> _recognizedFileExtensions = <String>{
    'dart', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'kt', 'kts', 'java',
    'py', 'rs', 'go', 'swift', 'c', 'cc', 'cpp', 'h', 'hpp', 'm', 'mm',
    'rb', 'php', 'cs', 'lua', 'zig', 'sh', 'bash', 'zsh', 'ps1', 'bat',
    'json', 'jsonl', 'yaml', 'yml', 'toml', 'ini', 'cfg', 'conf', 'env',
    'xml', 'plist', 'arb', 'gradle', 'properties', 'lock', 'md', 'mdx',
    'txt', 'rst', 'csv', 'tsv', 'log', 'sql', 'graphql', 'proto', 'frag',
    'vert', 'glsl', 'wgsl', 'html', 'htm', 'css', 'scss', 'less', 'vue',
    'svelte', 'svg', 'png', 'jpg', 'jpeg', 'webp', 'gif', 'pdf',
  };

  static const Set<String> _recognizedExactBasenames = <String>{
    'dockerfile', 'makefile', 'cmakelists.txt', 'podfile', 'gemfile',
    'procfile', 'justfile', 'rakefile', 'vagrantfile', 'license', 'readme',
  };

  static bool looksLikeFileOrFolderToken(String rawCandidate) {
    final trimmed = rawCandidate.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('session:')) return trimmed.length > 8;
    if (trimmed.endsWith('/') && trimmed.length > 1) return true;
    final parsed = ComposerInlineToken.parseFileLineAnchor(trimmed);
    final fp = parsed.filePath;
    if (fp.isEmpty) return false;
    if (fp.contains('/') && !fp.startsWith('http://') && !fp.startsWith('https://')) {
      return true;
    }
    final lower = fp.toLowerCase();
    if (_recognizedExactBasenames.contains(lower)) return true;
    final dot = lower.lastIndexOf('.');
    if (dot > 0 && dot < lower.length - 1) {
      final ext = lower.substring(dot + 1);
      if (_recognizedFileExtensions.contains(ext)) return true;
    }
    return false;
  }

  final Map<int, ComposerInlineToken> _tokensByCodeUnit = <int, ComposerInlineToken>{};
  final Map<String, int> _codeUnitsByKey = <String, int>{};
  final Map<String, String> _knownSessionLabels = <String, String>{};
  int _nextCodeUnit = kTokenBaseCodeUnit;

  void Function(int charOffset, int codeUnit, ComposerInlineToken token)? onTapInlineToken;
  void Function(int charOffset, int codeUnit, ComposerInlineToken token)? onRemoveInlineToken;

  ComposerInlineToken? tokenAtCodeUnit(int cu) => _tokensByCodeUnit[cu];

  void rememberSessionLabel(String sessionPathOrId, String label) {
    final clean = sessionPathOrId.trim().replaceFirst(RegExp(r'^session:'), '');
    final lbl = label.trim();
    if (clean.isNotEmpty && lbl.isNotEmpty) {
      _knownSessionLabels[clean] = lbl;
    }
  }

  /// Clears cached inline token metadata.
  ///
  /// When [retainActiveInText] is `false` (default), clears all stored tokens and resets
  /// sentinel allocation so private paths from Temporary Chat or another host never linger.
  /// When [retainActiveInText] is `true`, prunes only tokens not present in [text].
  void clearInlineTokens({bool retainActiveInText = false}) {
    if (!retainActiveInText || value.text.isEmpty) {
      _tokensByCodeUnit.clear();
      _codeUnitsByKey.clear();
      _nextCodeUnit = kTokenBaseCodeUnit;
      return;
    }
    final live = <int>{};
    final raw = value.text;
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      if (isInlineTokenCodeUnit(cu)) live.add(cu);
    }
    if (live.isEmpty) {
      _tokensByCodeUnit.clear();
      _codeUnitsByKey.clear();
      _nextCodeUnit = kTokenBaseCodeUnit;
      return;
    }
    _tokensByCodeUnit.removeWhere((cu, _) => !live.contains(cu));
    _codeUnitsByKey
      ..clear()
      ..addEntries(
        _tokensByCodeUnit.entries.map((e) => MapEntry(e.value.canonicalKey, e.key)),
      );
  }

  /// Clears cached session title labels so cross-host or temporary-chat labels never accumulate.
  void clearSessionLabels() {
    _knownSessionLabels.clear();
  }

  @visibleForTesting
  int get debugInlineTokenCount => _tokensByCodeUnit.length;

  @visibleForTesting
  int get debugCodeUnitKeyCount => _codeUnitsByKey.length;

  @visibleForTesting
  int get debugKnownSessionLabelCount => _knownSessionLabels.length;

  @visibleForTesting
  bool debugHasStoredTokenPath(String path) =>
      _tokensByCodeUnit.values.any((t) => t.canonicalPath == path || t.cleanFilePath == path);

  @visibleForTesting
  String? debugKnownSessionLabel(String sessionId) => _knownSessionLabels[sessionId];

  int registerInlineToken(ComposerInlineToken token) {
    if (token.isSession && token.label != null && token.label!.trim().isNotEmpty) {
      rememberSessionLabel(token.cleanFilePath, token.label!);
    }
    final resolved = (token.isSession && (token.label == null || token.label!.trim().isEmpty))
        ? ComposerInlineToken(
            kind: 'session',
            path: token.canonicalPath,
            label: _knownSessionLabels[token.cleanFilePath],
          )
        : ComposerInlineToken(
            kind: token.normalizedKind,
            path: token.canonicalPath,
            label: token.label,
          );
    final key = resolved.canonicalKey;
    final existing = _codeUnitsByKey[key];
    if (existing != null) {
      _tokensByCodeUnit[existing] = resolved;
      return existing;
    }
    int cu;
    if (_nextCodeUnit <= kTokenMaxCodeUnit) {
      cu = _nextCodeUnit++;
    } else {
      final liveInText = <int>{
        for (var i = 0; i < text.length; i++)
          if (isInlineTokenCodeUnit(text.codeUnitAt(i))) text.codeUnitAt(i),
      };
      cu = kTokenBaseCodeUnit;
      for (var probe = kTokenBaseCodeUnit; probe <= kTokenMaxCodeUnit; probe++) {
        if (!liveInText.contains(probe)) {
          cu = probe;
          final evicted = _tokensByCodeUnit.remove(probe);
          if (evicted != null) {
            _codeUnitsByKey.remove(evicted.canonicalKey);
          }
          break;
        }
      }
    }
    _tokensByCodeUnit[cu] = resolved;
    _codeUnitsByKey[key] = cu;
    return cu;
  }

  String charForToken(ComposerInlineToken token) =>
      String.fromCharCode(registerInlineToken(token));

  List<({int offset, int codeUnit, ComposerInlineToken token})> get inlineTokenOccurrences {
    final raw = value.text;
    if (raw.isEmpty) return const [];
    final out = <({int offset, int codeUnit, ComposerInlineToken token})>[];
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      if (isInlineTokenCodeUnit(cu)) {
        final tok = _tokensByCodeUnit[cu];
        if (tok != null) {
          out.add((offset: i, codeUnit: cu, token: tok));
        }
      }
    }
    return out;
  }

  List<ComposerInlineToken> get activeInlineTokens {
    final seen = <String>{};
    final out = <ComposerInlineToken>[];
    for (final occ in inlineTokenOccurrences) {
      if (seen.add('${occ.token.normalizedKind}::${occ.token.canonicalPath}')) {
        out.add(occ.token);
      }
    }
    return out;
  }

  bool containsReferencePath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return false;
    final cleanTarget = trimmed.startsWith('session:')
        ? trimmed.replaceFirst(RegExp(r'^session:'), '')
        : ComposerInlineToken.parseFileLineAnchor(trimmed).filePath;
    for (final occ in inlineTokenOccurrences) {
      if (occ.token.canonicalPath == trimmed || occ.token.cleanFilePath == cleanTarget) {
        return true;
      }
    }
    return false;
  }

  void insertInlineToken(
    ComposerInlineToken token, {
    int? replaceStart,
    int? replaceEnd,
  }) {
    final raw = value.text;
    final sel = value.selection;
    final start = (replaceStart ?? (sel.isValid ? sel.start : raw.length)).clamp(0, raw.length);
    final end = (replaceEnd ?? (sel.isValid ? sel.end : raw.length)).clamp(start, raw.length);
    final sentinel = charForToken(token);
    final nextText = raw.replaceRange(start, end, sentinel);
    value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + sentinel.length),
    );
  }

  bool removeTokenOccurrence({int? preferredOffset, required int codeUnit}) {
    final raw = value.text;
    if (raw.isEmpty) return false;
    int hit = -1;
    if (preferredOffset != null &&
        preferredOffset >= 0 &&
        preferredOffset < raw.length &&
        raw.codeUnitAt(preferredOffset) == codeUnit) {
      hit = preferredOffset;
    } else {
      for (var i = 0; i < raw.length; i++) {
        if (raw.codeUnitAt(i) == codeUnit) {
          hit = i;
          break;
        }
      }
    }
    if (hit < 0) return false;
    final sel = value.selection;
    final nextText = raw.replaceRange(hit, hit + 1, '');
    int nextCursor = nextText.length;
    if (sel.isValid) {
      final cur = sel.extentOffset;
      nextCursor = (cur > hit ? cur - 1 : cur).clamp(0, nextText.length);
    }
    value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextCursor),
    );
    return true;
  }

  bool removeTokensMatchingPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return false;
    final cleanTarget = trimmed.startsWith('session:')
        ? trimmed.replaceFirst(RegExp(r'^session:'), '')
        : ComposerInlineToken.parseFileLineAnchor(trimmed).filePath;
    final raw = value.text;
    final buf = StringBuffer();
    var removedBeforeCursor = 0;
    var removedAny = false;
    final oldCursor = value.selection.isValid
        ? value.selection.extentOffset.clamp(0, raw.length)
        : raw.length;
    for (var i = 0; i < raw.length; i++) {
      final cu = raw.codeUnitAt(i);
      if (isInlineTokenCodeUnit(cu)) {
        final tok = _tokensByCodeUnit[cu];
        if (tok != null &&
            (tok.canonicalPath == trimmed || tok.cleanFilePath == cleanTarget)) {
          removedAny = true;
          if (i < oldCursor) removedBeforeCursor++;
          continue;
        }
      }
      buf.writeCharCode(cu);
    }
    if (!removedAny) return false;
    final nextText = buf.toString();
    value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(
        offset: (oldCursor - removedBeforeCursor).clamp(0, nextText.length),
      ),
    );
    return true;
  }

  bool replaceTokenOccurrence({
    required int preferredOffset,
    required int oldCodeUnit,
    required ComposerInlineToken updatedToken,
  }) {
    final raw = value.text;
    int hit = -1;
    if (preferredOffset >= 0 &&
        preferredOffset < raw.length &&
        raw.codeUnitAt(preferredOffset) == oldCodeUnit) {
      hit = preferredOffset;
    } else {
      for (var i = 0; i < raw.length; i++) {
        if (raw.codeUnitAt(i) == oldCodeUnit) {
          hit = i;
          break;
        }
      }
    }
    if (hit < 0) return false;
    final newChar = charForToken(updatedToken);
    final nextText = raw.replaceRange(hit, hit + 1, newChar);
    final nextSel = value.selection.isValid
        ? TextSelection(
            baseOffset: value.selection.baseOffset.clamp(0, nextText.length),
            extentOffset: value.selection.extentOffset.clamp(0, nextText.length),
          )
        : TextSelection.collapsed(offset: (hit + 1).clamp(0, nextText.length));
    value = TextEditingValue(text: nextText, selection: nextSel);
    return true;
  }

  static bool _isAsciiEmailOrPathChar(int cu) =>
      (cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x2E ||
      cu == 0x5F ||
      cu == 0x2B ||
      cu == 0x2D ||
      cu == 0x2F;

  /// Serializes `value.text.substring(start, end)` back into human/wire `@path` text.
  String serializeRange(int start, int end, {bool forWirePrompt = false}) {
    final raw = value.text;
    if (raw.isEmpty) return '';
    final s = start.clamp(0, raw.length);
    final e = end.clamp(s, raw.length);
    if (s == e) return '';
    final slice = (s == 0 && e == raw.length) ? raw : raw.substring(s, e);
    if (!containsInlineToken(slice)) return slice;

    var hasNonSessionContent = false;
    if (forWirePrompt) {
      for (var i = 0; i < slice.length; i++) {
        final cu = slice.codeUnitAt(i);
        if (isInlineTokenCodeUnit(cu)) {
          final tok = _tokensByCodeUnit[cu];
          if (tok != null && !tok.isSession) {
            hasNonSessionContent = true;
            break;
          }
        } else if (cu > 0x20 && cu != 0x3000) {
          hasNonSessionContent = true;
          break;
        }
      }
    }

    final buf = StringBuffer();
    int? lastOutCu;
    void writeStr(String str) {
      if (str.isEmpty) return;
      buf.write(str);
      lastOutCu = str.codeUnitAt(str.length - 1);
    }

    for (var i = 0; i < slice.length; i++) {
      final cu = slice.codeUnitAt(i);
      if (!isInlineTokenCodeUnit(cu)) {
        buf.writeCharCode(cu);
        lastOutCu = cu;
        continue;
      }
      final tok = _tokensByCodeUnit[cu];
      if (tok == null) continue;
      if (forWirePrompt && tok.isSession) {
        final hasBefore = i > 0 && slice.substring(0, i).trim().isNotEmpty;
        final hasAfter = i + 1 < slice.length && slice.substring(i + 1).trim().isNotEmpty;
        if (hasBefore && hasAfter) {
          writeStr('「${tok.baseName}」');
        } else if (!hasNonSessionContent) {
          if (lastOutCu != null && lastOutCu! > 0x20) writeStr(' ');
          writeStr('「${tok.baseName}」');
        }
        continue;
      }
      final wireTok = tok.serializedToken;
      if (lastOutCu != null && _isAsciiEmailOrPathChar(lastOutCu!)) {
        writeStr(' ');
      }
      writeStr(wireTok);
      if (i + 1 < slice.length) {
        final nextCu = slice.codeUnitAt(i + 1);
        final nextIsSafeBoundary = nextCu <= 0x20 ||
            nextCu == 0x3000 ||
            isInlineTokenCodeUnit(nextCu) ||
            ChatComposerDock.isMentionBoundaryCodeUnit(nextCu);
        if (!nextIsSafeBoundary) {
          writeStr(' ');
        }
      }
    }
    return buf.toString();
  }

  /// Canonical draft / clipboard text with every atomic pill expanded back to `@path`.
  String get serializedText => serializeRange(0, value.text.length);

  /// Wire prompt text ready for `sendPrompt` (keeps `@file` inline, formats `@session` cleanly).
  String get serializedWirePrompt => serializeRange(0, value.text.length, forWirePrompt: true);

  /// Hydrates `@file`, `@file:L10-L25`, `@folder/`, and `@session:<id>` references outside
  /// backtick code spans into 1-code-unit atomic inline tokens.
  String hydrateSerializedString(
    String input, {
    Iterable<Map<String, dynamic>> knownReferences = const [],
    Set<String>? knownWorkspacePaths,
  }) {
    if (input.isEmpty) return '';
    final explicitByPath = <String, ComposerInlineToken>{};
    for (final raw in knownReferences) {
      final p = (raw['path'] ?? '').toString().trim();
      if (p.isEmpty) continue;
      final kind = (raw['kind'] ?? 'file').toString();
      final lbl = (raw['label'] ?? '').toString().trim();
      final tok = ComposerInlineToken(
        kind: kind,
        path: p,
        label: lbl.isNotEmpty ? lbl : null,
      );
      registerInlineToken(tok);
      explicitByPath[tok.canonicalPath] = tok;
      explicitByPath[tok.cleanFilePath] = tok;
    }
    if (!input.contains('@') && !input.contains('＠')) {
      return input;
    }

    // Protect fenced ```...``` and inline `...` code spans from `@` hydration!
    final codeOrMentionRe = RegExp(
      r'(```[\s\S]*?```|`[^`\n]+`)|([@＠][^\s\u3000，。！？；：、（）【】《》“”"' "'" r'()\[\]{}<>,;!?]+)',
    );
    final buf = StringBuffer();
    var last = 0;
    for (final m in codeOrMentionRe.allMatches(input)) {
      if (m.start > last) {
        buf.write(input.substring(last, m.start));
      }
      final codeHit = m.group(1);
      final mentionHit = m.group(2);
      if (codeHit != null) {
        buf.write(codeHit);
        last = m.end;
        continue;
      }
      if (mentionHit != null) {
        final prevCu = m.start > 0 ? input.codeUnitAt(m.start - 1) : 0;
        final isEmailPre = m.start > 0 &&
            ((prevCu >= 0x30 && prevCu <= 0x39) ||
                (prevCu >= 0x41 && prevCu <= 0x5A) ||
                (prevCu >= 0x61 && prevCu <= 0x7A) ||
                prevCu == 0x2E ||
                prevCu == 0x5F ||
                prevCu == 0x2B ||
                prevCu == 0x2D);
        if (isEmailPre) {
          buf.write(mentionHit);
          last = m.end;
          continue;
        }
        final rawBody = mentionHit.substring(1);
        final parsed = ComposerInlineToken.parseFileLineAnchor(rawBody);
        final explicitHit = explicitByPath[rawBody] ?? explicitByPath[parsed.filePath];
        final inWorkspaceSet = knownWorkspacePaths != null &&
            (knownWorkspacePaths.contains(rawBody) ||
                knownWorkspacePaths.contains(parsed.filePath));
        if (explicitHit != null || inWorkspaceSet || looksLikeFileOrFolderToken(rawBody)) {
          final ComposerInlineToken tok;
          if (rawBody.startsWith('session:')) {
            final sid = rawBody.replaceFirst(RegExp(r'^session:'), '');
            tok = ComposerInlineToken(
              kind: 'session',
              path: 'session:$sid',
              label: explicitHit?.label ?? _knownSessionLabels[sid],
            );
          } else if (rawBody.endsWith('/') && rawBody.length > 1) {
            tok = ComposerInlineToken(kind: 'folder', path: rawBody, label: explicitHit?.label);
          } else {
            tok = ComposerInlineToken(
              kind: explicitHit?.normalizedKind ?? 'file',
              path: rawBody,
              label: explicitHit?.label,
            );
          }
          buf.write(charForToken(tok));
          // Absorb a single artificial separator space right before CJK characters so
          // `serialize -> hydrate` round-trips cleanly without space inflation!
          if (m.end < input.length &&
              input.codeUnitAt(m.end) == 0x20 &&
              m.end + 1 < input.length &&
              input.codeUnitAt(m.end + 1) >= 0x2E80 &&
              !isInlineTokenCodeUnit(input.codeUnitAt(m.end + 1))) {
            last = m.end + 1;
            continue;
          }
        } else {
          buf.write(mentionHit);
        }
      }
      last = m.end;
    }
    if (last < input.length) {
      buf.write(input.substring(last));
    }
    return buf.toString();
  }

  void setTextHydratingTokens(
    String input, {
    Iterable<Map<String, dynamic>> knownReferences = const [],
    Set<String>? knownWorkspacePaths,
    int? cursorOffset,
  }) {
    final hydrated = hydrateSerializedString(
      input,
      knownReferences: knownReferences,
      knownWorkspacePaths: knownWorkspacePaths,
    );
    final targetCursor = (cursorOffset ?? hydrated.length).clamp(0, hydrated.length);
    value = TextEditingValue(
      text: hydrated,
      selection: TextSelection.collapsed(offset: targetCursor),
    );
  }

  static final RegExp _leadingSlashRe = RegExp(r'^([ \t]*)([/／][^\s/／\u3000，。！？；：、（）【】《》“”"' "'" r'\uE100-\uE8FF]+)');
  static final RegExp _inlineTokenRe = RegExp(
    r'(`[^`\n]+`)|((?:^|[^a-zA-Z0-9._+-])[@＠][^\s\u3000，。！？；：、（）【】《》“”"' "'" r'()\[\]{}<>,;!?\uE100-\uE8FF]+)',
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
    bool allowLeadingSlash = true,
  }) {
    if (input.isEmpty) return const [];
    final spans = <TextSpan>[];
    var pos = 0;

    final slashM = allowLeadingSlash ? _leadingSlashRe.firstMatch(input) : null;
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

  List<InlineSpan> _buildRichSegmentSpans(
    String fullText,
    int segStart,
    int segEnd, {
    required TextStyle? baseStyle,
    required Color primaryColor,
    required Color primarySoftBg,
    required Color sessionColor,
    required Color sessionSoftBg,
    required Color codeColor,
    required Color codeSoftBg,
    required Set<String> duplicateBasenames,
    required TextSelection selection,
  }) {
    if (segStart >= segEnd) return const [];
    final out = <InlineSpan>[];
    var plainRunStart = segStart;
    final hasRangeSel = selection.isValid && !selection.isCollapsed;
    final selLo = hasRangeSel ? selection.start : -1;
    final selHi = hasRangeSel ? selection.end : -1;

    void flushPlain(int end) {
      if (end <= plainRunStart) return;
      out.addAll(
        buildStyledSpans(
          fullText.substring(plainRunStart, end),
          baseStyle: baseStyle,
          primaryColor: primaryColor,
          primarySoftBg: primarySoftBg,
          sessionColor: sessionColor,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
          allowLeadingSlash: plainRunStart == 0,
        ),
      );
    }

    for (var i = segStart; i < segEnd; i++) {
      final cu = fullText.codeUnitAt(i);
      if (!isInlineTokenCodeUnit(cu)) continue;
      flushPlain(i);
      final tok = _tokensByCodeUnit[cu];
      if (tok == null) {
        out.add(TextSpan(text: String.fromCharCode(cu), style: baseStyle));
      } else {
        final isSelected = hasRangeSel && i >= selLo && i < selHi;
        final absOffset = i;
        out.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _InlineComposerReferencePill(
              key: ValueKey('inline-ref-$absOffset-$cu'),
              token: tok,
              showParentFolder: !tok.isSession && duplicateBasenames.contains(tok.baseName),
              selected: isSelected,
              onTap: onTapInlineToken != null
                  ? () => onTapInlineToken!(absOffset, cu, tok)
                  : null,
              onRemove: () {
                if (onRemoveInlineToken != null) {
                  onRemoveInlineToken!(absOffset, cu, tok);
                } else {
                  removeTokenOccurrence(preferredOffset: absOffset, codeUnit: cu);
                }
              },
            ),
          ),
        );
      }
      plainRunStart = i + 1;
    }
    flushPlain(segEnd);
    return out;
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
    final hasTokens = containsInlineToken(raw);
    // Fast-path plain text without any inline pills, `/`, `@`, or backticks -> zero overhead!
    if (!hasTokens &&
        !raw.contains('@') &&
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

    final duplicateBasenames = <String>{};
    if (hasTokens) {
      final seenPathsByBase = <String, String>{};
      for (var i = 0; i < raw.length; i++) {
        final cu = raw.codeUnitAt(i);
        if (!isInlineTokenCodeUnit(cu)) continue;
        final tok = _tokensByCodeUnit[cu];
        if (tok == null || tok.isSession) continue;
        final prevPath = seenPathsByBase[tok.baseName];
        if (prevPath != null && prevPath != tok.cleanFilePath) {
          duplicateBasenames.add(tok.baseName);
        } else {
          seenPathsByBase[tok.baseName] = tok.cleanFilePath;
        }
      }
    }

    final composing = value.composing;
    if (!withComposing || !composing.isValid || composing.isCollapsed) {
      return TextSpan(
        style: style,
        children: _buildRichSegmentSpans(
          raw,
          0,
          raw.length,
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
          duplicateBasenames: duplicateBasenames,
          selection: value.selection,
        ),
      );
    }

    // Preserve active CJK IME composing underline strictly without ever splitting composing text!
    final cStart = composing.start.clamp(0, raw.length);
    final cEnd = composing.end.clamp(cStart, raw.length);
    final children = <InlineSpan>[];
    if (cStart > 0) {
      children.addAll(
        _buildRichSegmentSpans(
          raw,
          0,
          cStart,
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
          duplicateBasenames: duplicateBasenames,
          selection: value.selection,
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
        _buildRichSegmentSpans(
          raw,
          cEnd,
          raw.length,
          baseStyle: style,
          primaryColor: t.primary,
          primarySoftBg: primarySoftBg,
          sessionColor: t.dusk,
          sessionSoftBg: sessionSoftBg,
          codeColor: codeColor,
          codeSoftBg: codeSoftBg,
          duplicateBasenames: duplicateBasenames,
          selection: value.selection,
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
    this.immersiveBackdrop = false,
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
  final bool immersiveBackdrop;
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
    if (cu <= 0x20 || cu == 0x3000 || GrassBagComposerTextController.isInlineTokenCodeUnit(cu)) {
      return true;
    }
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
  bool _takeoverCollapsed = false;
  int _pendingSlideDir = 0;
  Object? _lastTakeoverKey;
  bool _hasText = false;
  bool _compactNudgeDismissed = false;
  bool _wasImeComposing = false;
  int _lastImeComposingEndMs = 0;
  bool _editBranchResend = true;
  bool _suppressMentionReopen = false;
  bool _slashInsertedTempPrefix = false;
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
  bool _wasStreamOrStopActive = false;
  int _lastStreamEndedAtMs = 0;
  bool _submitting = false;
  Timer? _sendTapGuard;
  bool _awaitingEditAttachments = false;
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
  final Map<Object, ({Map<String, Set<String>> selected, Map<String, String> custom})>
      _questionDrafts = {};
  Object? _questionScope;
  bool _keyboardNavigatingSuggestions = false;
  List<SlashCommandItem> _latestCommands = const [];
  List<Map<String, String>> _latestRefs = const [];
  List<WorkspaceFileNode>? _cachedWorkspaceFilesRef;
  List<String> _cachedFlatFilePaths = const [];
  List<String> _cachedFolderPaths = const [];
  String _mentionCategory = 'all'; // 'all' | 'recent' | 'file' | 'folder' | 'session'
  int _multiPickedInSession = 0;
  int _lastObservedRawLen = 0;
  TextRange? _pastedCodeOfferRange;

  GrassBagComposerTextController? get _tokenController =>
      widget.controller is GrassBagComposerTextController
          ? widget.controller as GrassBagComposerTextController
          : null;

  String _serializedDraftText() => _tokenController?.serializedText ?? widget.controller.text;

  String _serializedWirePromptText() =>
      _tokenController?.serializedWirePrompt ?? widget.controller.text;

  Set<String> _knownWorkspacePathSet() {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final set = <String>{
      ...ctrl.getCachedMentionFilePaths(),
      ..._getFlattenedFilePaths(snap.workspaceFiles),
      for (final d in snap.workspaceDiffs)
        if (d.path.trim().isNotEmpty) d.path.trim(),
    };
    return set;
  }

  void _setControllerTextHydrated(
    String serialized, {
    Iterable<Map<String, dynamic>> knownReferences = const [],
    int? cursorOffset,
  }) {
    final tc = _tokenController;
    if (tc != null) {
      for (final s in ref.read(appProvider).sessions) {
        if (s.id.isNotEmpty && s.title.trim().isNotEmpty) {
          tc.rememberSessionLabel(s.id, s.title);
        }
      }
      tc.setTextHydratingTokens(
        serialized,
        knownReferences: knownReferences,
        knownWorkspacePaths: _knownWorkspacePathSet(),
        cursorOffset: cursorOffset,
      );
    } else {
      final off = (cursorOffset ?? serialized.length).clamp(0, serialized.length);
      widget.controller.value = TextEditingValue(
        text: serialized,
        selection: TextSelection.collapsed(offset: off),
      );
    }
  }

  void _bindTokenControllerCallbacks(TextEditingController c) {
    if (c is GrassBagComposerTextController) {
      c.onTapInlineToken = _handleTapInlineToken;
      c.onRemoveInlineToken = _handleRemoveInlineToken;
    }
  }

  void _unbindTokenControllerCallbacks(TextEditingController c) {
    if (c is GrassBagComposerTextController) {
      if (c.onTapInlineToken == _handleTapInlineToken) {
        c.onTapInlineToken = null;
      }
      if (c.onRemoveInlineToken == _handleRemoveInlineToken) {
        c.onRemoveInlineToken = null;
      }
    }
  }

  void _handleRemoveInlineToken(int charOffset, int codeUnit, ComposerInlineToken token) {
    final tc = _tokenController;
    if (tc == null) return;
    GrassBagHaptics.selection();
    tc.removeTokenOccurrence(preferredOffset: charOffset, codeUnit: codeUnit);
    setState(() {
      _pickedReferences.removeWhere(
        (r) =>
            !_isDetachedReference(r) &&
            ((r['path'] ?? '').toString() == token.canonicalPath ||
                _parseFileLineRange((r['path'] ?? '').toString()).filePath ==
                    token.cleanFilePath),
      );
      _hasText = widget.controller.text.trim().isNotEmpty;
    });
    _flushDraftSync();
  }

  void _handleTapInlineToken(int charOffset, int codeUnit, ComposerInlineToken token) {
    GrassBagHaptics.selection();
    if (_plusOpen) _setPlusOpen(false);
    if (_mentionTrigger != null) _dismissSuggestions();
    if (token.isSession) {
      final sid = token.cleanFilePath;
      showGrassBagSheet<void>(
        context,
        title: token.baseName,
        subtitle: '引用历史对话 ($sid)',
        icon: CupertinoIcons.chat_bubble_text_fill,
        preferredHeight: 210,
        bodyBuilder: (sheetCtx) {
          final tier = ref.read(appProvider).glassTier;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagPrimaryGlassButton(
                label: '跳转到该历史对话',
                icon: CupertinoIcons.arrow_right_circle,
                height: 40,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _flushDraftSync();
                  ref.read(appProvider.notifier).selectSession(sid);
                },
              ),
              const SizedBox(height: 8),
              GrassBagSecondaryGlassButton(
                label: '移除此对话引用',
                icon: CupertinoIcons.trash,
                height: 40,
                tier: tier,
                insideGlass: true,
                destructive: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _handleRemoveInlineToken(charOffset, codeUnit, token);
                },
              ),
            ],
          );
        },
      );
      return;
    }
    if (token.isFolder) {
      showGrassBagSheet<void>(
        context,
        title: token.baseName,
        subtitle: '已引用工作区目录：${token.cleanFilePath}',
        icon: CupertinoIcons.folder_fill,
        preferredHeight: 210,
        bodyBuilder: (sheetCtx) {
          final tier = ref.read(appProvider).glassTier;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagPrimaryGlassButton(
                label: '浏览并添加该目录下的文件',
                icon: CupertinoIcons.doc_text_search,
                height: 40,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  final val = widget.controller.value;
                  final cur = val.text;
                  final pos = val.selection.isValid
                      ? val.selection.extentOffset.clamp(0, cur.length)
                      : cur.length;
                  final ins = '@${token.cleanFilePath}';
                  final next = cur.replaceRange(pos, pos, ins);
                  _mentionCategory = 'file';
                  widget.controller.value = TextEditingValue(
                    text: next,
                    selection: TextSelection.collapsed(offset: pos + ins.length),
                  );
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) widget.focusNode.requestFocus();
                  });
                },
              ),
              const SizedBox(height: 8),
              GrassBagSecondaryGlassButton(
                label: '移除目录引用',
                icon: CupertinoIcons.trash,
                height: 40,
                tier: tier,
                insideGlass: true,
                destructive: true,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _handleRemoveInlineToken(charOffset, codeUnit, token);
                },
              ),
            ],
          );
        },
      );
      return;
    }
    if (token.cleanFilePath.isEmpty) return;
    showWorkspaceFilePreviewSheet(
      context,
      path: token.cleanFilePath,
      title: token.baseName,
      initialLine: token.startLine,
      highlightEndLine: token.endLine,
      popOnApplyReference: true,
      onApplyReference: (updatedPath) {
        final tc = _tokenController;
        if (tc == null) return;
        final updatedTok = ComposerInlineToken(
          kind: 'file',
          path: updatedPath,
          label: token.label,
        );
        tc.replaceTokenOccurrence(
          preferredOffset: charOffset,
          oldCodeUnit: codeUnit,
          updatedToken: updatedTok,
        );
        _flushDraftSync();
      },
    );
  }

  List<Map<String, dynamic>> _collectActiveReferencesForSend(String serializedText) {
    final out = <Map<String, dynamic>>[];
    final seen = <String>{};
    void addMap(Map<String, dynamic> m) {
      final kind = (m['kind'] ?? 'file').toString();
      final path = (m['path'] ?? '').toString().trim();
      if (path.isEmpty) return;
      final key = '$kind::$path';
      if (!seen.add(key)) return;
      out.add(<String, dynamic>{
        'kind': kind,
        'path': path,
        if (m['label'] != null && m['label'].toString().trim().isNotEmpty)
          'label': m['label'].toString().trim(),
      });
    }

    final tc = _tokenController;
    if (tc != null) {
      for (final tok in tc.activeInlineTokens) {
        addMap(tok.toReferenceMap());
      }
    }
    for (final r in _pickedReferences) {
      final p = (r['path'] ?? '').toString().trim();
      if (p.isEmpty) continue;
      if (_isDetachedReference(r) ||
          serializedText.contains('@$p') ||
          serializedText.contains('＠$p')) {
        addMap(r);
      }
    }
    return out;
  }

  Set<String> _currentlyReferencedCleanPaths() {
    final out = <String>{};
    final tc = _tokenController;
    if (tc != null) {
      for (final tok in tc.activeInlineTokens) {
        out.add(tok.canonicalPath);
        out.add(tok.cleanFilePath);
        if (tok.isSession) out.add('session:${tok.cleanFilePath}');
      }
    }
    for (final r in _pickedReferences) {
      final p = (r['path'] ?? '').toString().trim();
      if (p.isNotEmpty) {
        out.add(p);
        out.add(_parseFileLineRange(p).filePath);
      }
    }
    return out;
  }

  Widget _wrapEditableWithTokenClipboardActions({required Widget child}) {
    final tc = _tokenController;
    if (tc == null) return child;
    return Actions(
      actions: <Type, Action<Intent>>{
        CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
          onInvoke: (intent) {
            final val = tc.value;
            final sel = val.selection;
            if (!sel.isValid || sel.isCollapsed) return null;
            final slice = val.text.substring(sel.start, sel.end);
            final serialized = tc.serializeRange(sel.start, sel.end);
            unawaited(Clipboard.setData(ClipboardData(text: serialized)));
            if (intent.collapseSelection) {
              final next = val.text.replaceRange(sel.start, sel.end, '');
              tc.value = TextEditingValue(
                text: next,
                selection: TextSelection.collapsed(offset: sel.start.clamp(0, next.length)),
              );
            } else if (!GrassBagComposerTextController.containsInlineToken(slice)) {
              // Selection already copied cleanly.
            }
            return null;
          },
        ),
      },
      child: child,
    );
  }

  EditableTextContextMenuBuilder _buildTokenAwareContextMenu() {
    final baseBuilder = buildGrassBagEditableContextMenuWithPasteFallback(
      onEmptyPlainClipboardPaste: () => _tryPasteClipboardBinaryAttachment(showEmptyToast: true),
    );
    return (BuildContext ctx, EditableTextState editableState) {
      final tc = _tokenController;
      final sel = editableState.textEditingValue.selection;
      final hasTokenInSel = tc != null &&
          sel.isValid &&
          !sel.isCollapsed &&
          GrassBagComposerTextController.containsInlineToken(
            editableState.textEditingValue.text.substring(sel.start, sel.end),
          );
      if (!hasTokenInSel) {
        return baseBuilder(ctx, editableState);
      }
      final items = editableState.contextMenuButtonItems.map((item) {
        if (item.type == ContextMenuButtonType.copy) {
          return ContextMenuButtonItem(
            type: ContextMenuButtonType.copy,
            label: item.label,
            onPressed: () {
              final curSel = tc.value.selection;
              if (curSel.isValid && !curSel.isCollapsed) {
                final serialized = tc.serializeRange(curSel.start, curSel.end);
                unawaited(Clipboard.setData(ClipboardData(text: serialized)));
              }
              editableState.hideToolbar();
            },
          );
        }
        if (item.type == ContextMenuButtonType.cut) {
          return ContextMenuButtonItem(
            type: ContextMenuButtonType.cut,
            label: item.label,
            onPressed: () {
              final curVal = tc.value;
              final curSel = curVal.selection;
              if (curSel.isValid && !curSel.isCollapsed) {
                final serialized = tc.serializeRange(curSel.start, curSel.end);
                unawaited(Clipboard.setData(ClipboardData(text: serialized)));
                final next = curVal.text.replaceRange(curSel.start, curSel.end, '');
                tc.value = TextEditingValue(
                  text: next,
                  selection: TextSelection.collapsed(
                    offset: curSel.start.clamp(0, next.length),
                  ),
                );
              }
              editableState.hideToolbar();
            },
          );
        }
        return item;
      }).toList(growable: false);
      return AdaptiveTextSelectionToolbar.buttonItems(
        anchors: editableState.contextMenuAnchors,
        buttonItems: items,
      );
    };
  }

  void _wrapPastedOrSelectedCodeInFence() {
    HapticFeedback.selectionClick();
    final val = widget.controller.value;
    final raw = val.text;
    if (raw.isEmpty) return;
    int start = 0;
    int end = raw.length;
    if (val.selection.isValid && !val.selection.isCollapsed) {
      start = val.selection.start.clamp(0, raw.length);
      end = val.selection.end.clamp(start, raw.length);
    } else if (_pastedCodeOfferRange != null &&
        _pastedCodeOfferRange!.isValid &&
        _pastedCodeOfferRange!.start >= 0 &&
        _pastedCodeOfferRange!.end <= raw.length &&
        _pastedCodeOfferRange!.end > _pastedCodeOfferRange!.start) {
      start = _pastedCodeOfferRange!.start;
      end = _pastedCodeOfferRange!.end;
    }
    final snippet = raw.substring(start, end).trim();
    if (snippet.isEmpty) return;
    final needLeadNl = start > 0 && raw.codeUnitAt(start - 1) != 0x0A;
    final fenced = '${needLeadNl ? '\n' : ''}```\n$snippet\n```\n';
    final nextText = raw.replaceRange(start, end, fenced);
    final nextOffset = (start + fenced.length).clamp(0, nextText.length);
    setState(() => _pastedCodeOfferRange = null);
    widget.controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextOffset),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  void _applyMarkdownFormatInComposer({
    required String kind, // 'inline_code' | 'code_block' | 'bullet' | 'quote'
  }) {
    HapticFeedback.selectionClick();
    final val = widget.controller.value;
    final raw = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start.clamp(0, raw.length) : raw.length;
    final end = sel.isValid ? sel.end.clamp(start, raw.length) : raw.length;
    final selected = raw.substring(start, end);
    switch (kind) {
      case 'inline_code':
        final ins = selected.isNotEmpty ? '`$selected`' : '``';
        final next = raw.replaceRange(start, end, ins);
        final off = selected.isNotEmpty ? start + ins.length : start + 1;
        widget.controller.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: off.clamp(0, next.length)),
        );
      case 'code_block':
        final needLeadNl = start > 0 && raw.codeUnitAt(start - 1) != 0x0A;
        final prefix = '${needLeadNl ? '\n' : ''}```\n';
        final suffix = '\n```\n';
        final ins = '$prefix$selected$suffix';
        final next = raw.replaceRange(start, end, ins);
        final off = selected.isNotEmpty ? start + ins.length : start + prefix.length;
        widget.controller.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: off.clamp(0, next.length)),
        );
      case 'bullet':
      case 'quote':
        final marker = kind == 'bullet' ? '- ' : '> ';
        if (selected.contains('\n')) {
          final transformed = selected.split('\n').map((l) => '$marker$l').join('\n');
          final next = raw.replaceRange(start, end, transformed);
          widget.controller.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: (start + transformed.length).clamp(0, next.length)),
          );
        } else {
          final atLineStart = start == 0 || raw.codeUnitAt(start - 1) == 0x0A;
          final ins = atLineStart ? marker : '\n$marker';
          final next = raw.replaceRange(start, start, ins);
          widget.controller.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: (start + ins.length).clamp(0, next.length)),
          );
        }
    }
  }

  bool get _isDesktopPlatform =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  static bool _isInstantSlashCommand(String command, {required bool isEmptyChat}) {
    // Only execute harmless empty-chat toggles or read-only `/status`/`/export` immediately on
    // popup row tap; inside an active conversation, `/new`, `/temp`, `/plan`, `/fork`, and `/stop`
    // prefill into the composer so scrolling the `/` list never accidentally wipes or aborts work!
    if (isEmptyChat &&
        const {'/new', '/temp', '/incognito', '/ephemeral', '/plan', '/status'}.contains(command)) {
      return true;
    }
    return const {'/status', '/export'}.contains(command);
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

  void _removePickedReference(String path) {
    if (_lastQueueEditorText != null) _queueEditRevision++;
    final idx = _pickedReferences.indexWhere((r) => r['path'] == path);
    if (idx >= 0) _invalidateSubmittedDraft();
    final wasDetached = idx >= 0 && _isDetachedReference(_pickedReferences[idx]);
    setState(() {
      _pickedReferences.removeWhere((r) => r['path'] == path);
    });
    final tc = _tokenController;
    if (tc != null && tc.removeTokensMatchingPath(path)) {
      setState(() {
        _hasText = widget.controller.text.trim().isNotEmpty;
      });
      _flushDraftSync();
      return;
    }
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
    _setControllerTextHydrated(restore);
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
      final splitEdit = GrassBagController.splitLeadingMarkdownQuote(editCtx.originalText);
      final cleanEditBody = splitEdit.body;
      final tc = _tokenController;
      if (splitEdit.quote != null ||
          (tc != null &&
              widget.controller.text == editCtx.originalText &&
              (cleanEditBody.contains('@') || cleanEditBody.contains('＠')))) {
        _suppressDraftSync = true;
        try {
          _setControllerTextHydrated(
            cleanEditBody,
            knownReferences: editCtx.references,
          );
        } finally {
          _suppressDraftSync = false;
        }
      }
      final hydrated = <Map<String, dynamic>>[];
      for (final raw in editCtx.references) {
        final p = (raw['path'] ?? '').toString().trim();
        if (p.isEmpty) continue;
        final kind = (raw['kind'] ?? 'file').toString();
        final alreadyInline = tc != null
            ? tc.containsReferencePath(p)
            : (kind != 'session' && cleanEditBody.contains('@$p'));
        if (tc != null && alreadyInline) {
          continue;
        }
        hydrated.add({
          'kind': kind,
          'path': p,
          if ((raw['label'] ?? '').toString().isNotEmpty) 'label': raw['label'].toString(),
          if (kind == 'session' || !alreadyInline) 'detached': true,
        });
      }
      if (mounted) {
        setState(() {
          _activeQuote = splitEdit.quote != null && splitEdit.quote!.isNotEmpty
              ? ComposerQuoteContext(
                  text: splitEdit.quote!,
                  sourceLabel: '原引用内容',
                  turnId: editCtx.turnId,
                )
              : null;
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
        if (shiftPressed && event.logicalKey != LogicalKeyboardKey.tab && _mentionTrigger == '@') {
          final idx = _activeSuggestionIdxNotifier.value.clamp(0, count - 1);
          final refItem = _latestRefs[idx];
          _toggleMultiPickReference(refItem);
          return KeyEventResult.handled;
        }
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

    // Power-user shortcut: press ArrowUp in an empty composer on any hardware keyboard to edit the last prompt!
    if (event is KeyDownEvent &&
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
            _setControllerTextHydrated(
              txt,
              knownReferences: turn.userMessage?.references ?? const [],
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

      final snapForEnter = ref.read(appProvider);
      final isIpadHardwareEnter =
          GrassBagAppleNativeUi.isIpad(context) && snapForEnter.enterToSendOverride == null;
      final enterToSend = snapForEnter.enterToSend || isIpadHardwareEnter;
      if (shiftPressed && cmdOrCtrlPressed && snapForEnter.isStreaming) {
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
    _lastObservedRawLen = widget.controller.text.length;
    _bindTokenControllerCallbacks(widget.controller);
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
      _unbindTokenControllerCallbacks(oldWidget.controller);
      oldWidget.controller.removeListener(_onTextChanged);
      _bindTokenControllerCallbacks(widget.controller);
      widget.controller.addListener(_onTextChanged);
      _hasText = widget.controller.text.trim().isNotEmpty;
      _lastObservedRawLen = widget.controller.text.length;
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
    _releaseRestoredQueue();
    _sendTapGuard?.cancel();
    _refDebounceTimer?.cancel();
    _finishDraftSync();
    _clearedUndoTimer?.cancel();
    _unbindTokenControllerCallbacks(widget.controller);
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
    }
  }

  void _syncSuggestionsNotifier(bool open) {
    final n = widget.suggestionsOpenNotifier;
    if (n != null && n.value != open) {
      n.value = open;
    }
  }

  void _dismissSuggestions({bool stripEmptyMentionTrigger = false}) {
    _refDebounceTimer?.cancel();
    _refReqSeq++;
    var strippedTempSlash = false;
    if (_slashInsertedTempPrefix && _mentionTrigger == '/') {
      _slashInsertedTempPrefix = false;
      final raw = widget.controller.text;
      if (raw == '/' || raw.startsWith('/ ')) {
        final next = raw == '/' ? '' : raw.substring(2);
        _suppressMentionReopen = true;
        try {
          widget.controller.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
          strippedTempSlash = true;
        } finally {
          _suppressMentionReopen = false;
        }
      }
    }
    final shouldStripTrigger = !strippedTempSlash &&
        (stripEmptyMentionTrigger || _multiPickedInSession > 0) &&
        _mentionTrigger == '@' &&
        _mentionStartOffset >= 0;
    if (shouldStripTrigger) {
      final val = widget.controller.value;
      final raw = val.text;
      final cursor = val.selection.isValid
          ? val.selection.baseOffset.clamp(0, raw.length)
          : raw.length;
      if (_mentionStartOffset < raw.length && _mentionStartOffset <= cursor) {
        final tokenEnd = _findTokenEnd(raw, cursor);
        var stripStart = _mentionStartOffset;
        if (stripStart > 0 &&
            raw.codeUnitAt(stripStart - 1) == 0x20 &&
            (stripStart == 1 ||
                GrassBagComposerTextController.isInlineTokenCodeUnit(
                  raw.codeUnitAt(stripStart - 2),
                ))) {
          stripStart--;
        }
        _suppressMentionReopen = true;
        try {
          final next = raw.replaceRange(stripStart, tokenEnd, '');
          widget.controller.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: stripStart.clamp(0, next.length)),
          );
        } finally {
          _suppressMentionReopen = false;
        }
      }
    }
    setState(() {
      if (!shouldStripTrigger && !strippedTempSlash && _mentionStartOffset >= 0 && _mentionTrigger != null) {
        _dismissedTokenStart = _mentionStartOffset;
        _dismissedTrigger = _mentionTrigger;
      } else {
        _dismissedTokenStart = null;
        _dismissedTrigger = null;
      }
      _hasText = widget.controller.text.trim().isNotEmpty;
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
      _mentionCategory = 'all';
      _multiPickedInSession = 0;
      _loadingRefs = false;
      _remoteRefs = const [];
      _keyboardNavigatingSuggestions = false;
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
    _flushDraftSync();
  }

  void _onExternalPlusChanged() {
    final next = widget.plusOpenNotifier?.value ?? false;
    if (next != _plusOpen) {
      _setPlusOpen(next, fromExternal: true);
    }
  }

  void _setPlusOpen(bool open, {bool fromExternal = false}) {
    // Browsing the attachment menu need not end an ordinary Apple draft.
    // A selected tool can dismiss focus before presenting its actual route.
    final keepEditing = _useAndroidPlusDeck ||
        (GrassBagAppleNativeUi.isIosOrIpad && !ref.read(appProvider).isTemporaryChat);
    final visibleAboveIme = MediaQuery.maybeOf(context);
    final imeTooTall = visibleAboveIme != null && visibleAboveIme.viewInsets.bottom > 0 &&
        visibleAboveIme.size.height - visibleAboveIme.viewInsets.bottom < 285;
    if (open && widget.focusNode.hasFocus && (!keepEditing || imeTooTall)) {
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

  static (String, int, bool, int) _editorScope(GrassBagAppState s) =>
      (s.activeHostId, s.sessionRenderGen, s.isTemporaryChat, s.newChatSignal);

  // Only the editing viewport changes backend. No runner may dispatch a route,
  // permission, model, host, or session ID; normal send/steer always go through
  // the same guarded controller and draft recovery path as the action button.
  Widget _buildEditor({
    required (String, int, bool, int) scope,
    required bool enterToSend,
    required String placeholder,
    required int maxLines,
    required Widget fallback,
  }) {
    if (!GrassBagAppleNativeUi.isApplePlatform) return fallback;
    bool inScope() => mounted && _editorScope(ref.read(appProvider)) == scope;
    final snapshot = ref.read(appProvider);
    return GbComposerEditor(
      key: ValueKey(scope),
      controller: widget.controller,
      focusNode: widget.focusNode,
      maxLines: maxLines,
      placeholder: placeholder,
      private: scope.$3,
      enterToSend: enterToSend,
      hardwareSend: enterToSend ||
          (GrassBagAppleNativeUi.isIpad(context) && snapshot.enterToSendOverride == null),
      inScope: inScope,
      plainText: (text) =>
          !GrassBagComposerTextController.containsInlineToken(text) &&
          !text.contains('@') && !text.contains('＠') && !text.contains('`') &&
          !text.trimLeft().startsWith('/') && !text.trimLeft().startsWith('／'),
      onCommand: (command) {
        if (!inScope() || isGrassBagContextMenuOpen || _mentionTrigger != null) return;
        if (command == 'paste') {
          unawaited(_tryPasteClipboardBinaryAttachment(showEmptyToast: true));
          return;
        }
        if (command == 'up' || command == 'escape') {
          final up = command == 'up';
          _handleComposerKeyEvent(widget.focusNode, KeyDownEvent(
            physicalKey: up ? PhysicalKeyboardKey.arrowUp : PhysicalKeyboardKey.escape,
            logicalKey: up ? LogicalKeyboardKey.arrowUp : LogicalKeyboardKey.escape,
            timeStamp: Duration.zero,
          ));
          return;
        }
        if (DateTime.now().millisecondsSinceEpoch - _lastImeComposingEndMs < 110) return;
        if (command == 'steer' && ref.read(appProvider).isStreaming) {
          unawaited(_submit(mode: 'steer'));
        } else if (command == 'send') {
          unawaited(_submit());
        }
      },
      fallback: fallback,
    );
  }

  Future<bool> _tryPasteClipboardBinaryAttachment({bool showEmptyToast = false}) async {
    final scope = _editorScope(ref.read(appProvider));
    final picked = await GrassBagNativeBridge.instance.readClipboardBinaryItem();
    if (!mounted || _editorScope(ref.read(appProvider)) != scope) return false;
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
    final tc = _tokenController;
    final prepared = tc != null
        ? tc.hydrateSerializedString(raw, knownWorkspacePaths: _knownWorkspacePathSet())
        : raw;
    final val = widget.controller.value;
    final cur = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start.clamp(0, cur.length) : cur.length;
    final end = sel.isValid ? sel.end.clamp(start, cur.length) : cur.length;
    final updated = cur.replaceRange(start, end, prepared);
    final lineCount = '\n'.allMatches(raw).length + 1;
    if ((lineCount >= 5 || raw.length >= 240) && !raw.contains('```')) {
      _pastedCodeOfferRange = TextRange(start: start, end: start + prepared.length);
    }
    widget.controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + prepared.length),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  void _clearDraftAndAttachments() {
    final ctrl = ref.read(appProvider.notifier);
    final snap = ref.read(appProvider);
    final prevText = _serializedDraftText();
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
      _pastedCodeOfferRange = null;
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
    _setControllerTextHydrated(saved.text, knownReferences: saved.refs);
    _flushDraftSync();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  List<GrassBagContextMenuItem> _buildEffortMenuItems(
    GrassBagAppState snap,
    ModelCatalogEntry activeEntry,
    GrassBagTokens t, {
    bool includeSwitchModelItem = false,
  }) {
    final ctrl = ref.read(appProvider.notifier);
    final curEffortId = (snap.selectedModelEffortId.isNotEmpty
            ? snap.selectedModelEffortId
            : activeEntry.defaultEffort)
        .trim()
        .toLowerCase();
    return [
      for (final opt in activeEntry.efforts)
        () {
          final optIdLower = opt.id.trim().toLowerCase();
          final isSelected = optIdLower == curEffortId ||
              (curEffortId.isEmpty && opt.zhLabel == snap.selectedModelEffort);
          final isDefault = activeEntry.defaultEffort.trim().isNotEmpty &&
              optIdLower == activeEntry.defaultEffort.trim().toLowerCase();
          return GrassBagContextMenuItem(
            label: opt.zhLabel,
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
          );
        }(),
      if (includeSwitchModelItem)
        GrassBagContextMenuItem(
          label: '切换模型…',
          icon: CupertinoIcons.sparkles,
          dividerBefore: true,
          onTap: () => showModelSheet(
            context,
            ref,
            onOpenModelSettings: widget.onOpenModelSettings,
          ),
        ),
    ];
  }

  GrassBagLongPressMenuSpec? _buildEffortLongPressMenu(BuildContext context) {
    final snap = ref.read(appProvider);
    final activeEntry = snap.selectedModelEntry;
    if (activeEntry == null || activeEntry.efforts.length < 2) return null;
    final t = GrassBagTokens.of(context);
    return GrassBagLongPressMenuSpec(
      headerTitle: '选择思考深度',
      headerSubtitle: activeEntry.shortLabel,
      menuWidth: 232.0,
      preferAbove: true,
      items: _buildEffortMenuItems(
        snap,
        activeEntry,
        t,
        includeSwitchModelItem: false,
      ),
    );
  }

  void _openEffortQuickPicker(BuildContext anchorContext) {
    final snap = ref.read(appProvider);
    final activeEntry = snap.selectedModelEntry;
    if (activeEntry == null || activeEntry.efforts.length < 2) return;
    if (_plusOpen) _setPlusOpen(false);
    final t = GrassBagTokens.of(context);
    final box = anchorContext.findRenderObject();
    final Rect? targetRect = (box is RenderBox && box.hasSize && box.attached)
        ? (box.localToGlobal(Offset.zero) & box.size)
        : null;
    GrassBagHaptics.selection();
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: snap.glassTier,
        targetRect: targetRect,
        preferAbove: true,
        menuWidth: 236.0,
        headerTitle: '选择思考深度',
        headerSubtitle: activeEntry.shortLabel,
        items: _buildEffortMenuItems(
          snap,
          activeEntry,
          t,
          includeSwitchModelItem: true,
        ),
      ),
    );
  }

  void _openExpandedComposerSheet() {
    final openingState = GrassBagAppleNativeUi.isIosOrIpad
        ? ref.read(appProvider)
        : null;
    final referenceOwner = openingState == null || openingState.isTemporaryChat
        ? null
        : (openingState.chatScope, openingState.newChatSignal);
    if (_plusOpen) _setPlusOpen(false);
    showGrassBagSheet<void>(
      context,
      title: '长文编辑',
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
                hasAttachments: s.pendingAttachments.isNotEmpty,
              ),
            ),
          );
          final editCtx = widget.editingContextNotifier?.value;
          final sendLabel = editCtx != null
              ? ((editCtx.canBranchOrRestart && _editBranchResend)
                  ? (editCtx.isFirstTurn ? '新会话重发' : '分支重发')
                  : '发送修改')
              : '发送';
          final referenceParentRoute =
              referenceOwner == null ? null : ModalRoute.of(sheetCtx);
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
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: st.isDark
                          ? Colors.white.withValues(alpha: 0.06)
                          : Colors.white.withValues(alpha: 0.72),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(18),
                        side: BorderSide(color: st.sep, width: 0.7),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: _wrapEditableWithTokenClipboardActions(
                      child: TextField(
                        controller: widget.controller,
                        undoController: _undoCtrl,
                        autofocus: true,
                        maxLines: null,
                        expands: true,
                        textAlignVertical: TextAlignVertical.top,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        contextMenuBuilder: _buildTokenAwareContextMenu(),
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
                ),
              ),
              const SizedBox(height: 10),
              // Quick Formatting & Reference Toolbar inside Fullscreen Long-Form Editor!
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                physics: const BouncingScrollPhysics(),
                child: Row(
                  children: [
                    _ExpandedFormatChip(
                      key: const ValueKey('expanded-editor-ref-btn'),
                      icon: CupertinoIcons.at,
                      label: '引用文件',
                      accent: true,
                      onTap: () => _openQuickReferenceModalSheet(
                        sheetCtx,
                        ordinaryOwner: referenceOwner,
                        editorRoute: referenceParentRoute,
                      ),
                    ),
                    const SizedBox(width: 6),
                    _ExpandedFormatChip(
                      key: const ValueKey('expanded-editor-inline-code-btn'),
                      icon: CupertinoIcons.chevron_left_slash_chevron_right,
                      label: '行内代码',
                      onTap: () => _applyMarkdownFormatInComposer(kind: 'inline_code'),
                    ),
                    const SizedBox(width: 6),
                    _ExpandedFormatChip(
                      key: const ValueKey('expanded-editor-code-block-btn'),
                      icon: CupertinoIcons.rectangle_on_rectangle,
                      label: '代码块',
                      onTap: () => _applyMarkdownFormatInComposer(kind: 'code_block'),
                    ),
                    const SizedBox(width: 6),
                    _ExpandedFormatChip(
                      key: const ValueKey('expanded-editor-bullet-btn'),
                      icon: CupertinoIcons.list_bullet,
                      label: '列表',
                      onTap: () => _applyMarkdownFormatInComposer(kind: 'bullet'),
                    ),
                    const SizedBox(width: 6),
                    _ExpandedFormatChip(
                      key: const ValueKey('expanded-editor-quote-btn'),
                      icon: CupertinoIcons.quote_bubble,
                      label: '引用段',
                      onTap: () => _applyMarkdownFormatInComposer(kind: 'quote'),
                    ),
                    const SizedBox(width: 6),
                    ValueListenableBuilder<UndoHistoryValue>(
                      valueListenable: _undoCtrl,
                      builder: (_, undoVal, __) => Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _ExpandedFormatChip(
                            key: const ValueKey('expanded-editor-undo-btn'),
                            icon: CupertinoIcons.arrow_uturn_left,
                            label: '撤销',
                            enabled: undoVal.canUndo,
                            onTap: undoVal.canUndo ? _undoCtrl.undo : null,
                          ),
                          const SizedBox(width: 6),
                          _ExpandedFormatChip(
                            key: const ValueKey('expanded-editor-redo-btn'),
                            icon: CupertinoIcons.arrow_uturn_right,
                            label: '重做',
                            enabled: undoVal.canRedo,
                            onTap: undoVal.canRedo ? _undoCtrl.redo : null,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: widget.controller,
                builder: (_, val, __) {
                  final serialized = _serializedDraftText();
                  final len = serialized.length;
                  final lines = val.text.isEmpty ? 0 : '\n'.allMatches(val.text).length + 1;
                  final refCount = _tokenController?.activeInlineTokens.length ?? 0;
                  final canSend = val.text.trim().isNotEmpty || snap.hasAttachments;
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          '$len 字 · $lines 行${refCount > 0 ? ' · $refCount 引用' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: st.text3,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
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
                      GrassBagGlassLongPressTrigger(
                        tier: snap.glassTier,
                        enabled: canSend && !_submitting,
                        anticipationBorderRadius: 19.0,
                        menuBuilder: (menuCtx) => _buildSendOrbLongPressMenu(
                          menuCtx,
                          hasText: canSend,
                          onBeforeSubmitAction: () {
                            if (Navigator.of(sheetCtx).canPop()) {
                              Navigator.of(sheetCtx).pop();
                            }
                          },
                        ),
                        child: GrassBagPrimaryGlassButton(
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

  void _openQuickReferenceModalSheet(
    BuildContext parentCtx, {
    (ChatSessionScope, int)? ordinaryOwner,
    ModalRoute<dynamic>? editorRoute,
  }) {
    bool stillOwnsReference() {
      if (!mounted || editorRoute?.isActive != true) return false;
      final live = ref.read(appProvider);
      return (live.chatScope, live.newChatSignal) == ordinaryOwner;
    }

    // The sheets can outlive a draft rebind. Never apply an old selection to
    // the shared text controller, even between a host change and its redraw.
    if (ordinaryOwner != null &&
        (!stillOwnsReference() || editorRoute?.isCurrent != true)) {
      return;
    }
    showGrassBagSheet<void>(
      parentCtx,
      title: '插入引用',
      icon: CupertinoIcons.at,
      preferredHeight: 420,
      scrollableBody: false,
      bodyBuilder: (sheetCtx) => _FullscreenQuickReferenceSheetBody(
        stillOwnsReference: ordinaryOwner == null ? null : stillOwnsReference,
        onToggleReference: (item) {
          final path = (item['path'] ?? '').trim();
          if (path.isEmpty) return;
          final kind = item['kind'] ?? 'file';
          final label = item['label'];
          final tc = _tokenController;
          if (tc != null) {
            if (tc.containsReferencePath(path)) {
              tc.removeTokensMatchingPath(path);
            } else {
              tc.insertInlineToken(
                ComposerInlineToken(kind: kind, path: path, label: label),
              );
            }
            setState(() {
              _hasText = widget.controller.text.trim().isNotEmpty;
            });
            _flushDraftSync();
          } else {
            _applyExternalComposerInsert(
              ComposerExternalInsert(
                seq: 0,
                filePath: path,
                fileLabel: label,
                kind: kind,
                insertIntoText: true,
                requestFocus: false,
              ),
            );
          }
        },
        isReferenced: (path) => _currentlyReferencedCleanPaths().contains(path),
      ),
    );
  }

  GrassBagLongPressMenuSpec _buildMentionLongPressMenu(BuildContext context) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final scope = _editorScope(snap);
    final quickFiles = <({String path, String badge})>[];
    final seen = <String>{};

    for (final d in snap.workspaceDiffs) {
      final p = d.path.trim();
      if (p.isEmpty || !seen.add(p)) continue;
      final badge = d.summary == '新增'
          ? 'A +${d.added}'
          : (d.summary == '已删除' ? 'D -${d.removed}' : 'M +${d.added}');
      quickFiles.add((path: p, badge: badge));
      if (quickFiles.length >= 5) break;
    }

    if (quickFiles.length < 5) {
      for (var ti = snap.turns.length - 1; ti >= 0 && quickFiles.length < 5; ti--) {
        final turn = snap.turns[ti];
        for (final deliv in turn.deliverables) {
          final dp = (deliv['path'] ?? '').toString().trim();
          if (dp.isNotEmpty && !dp.startsWith('http') && seen.add(dp)) {
            quickFiles.add((path: dp, badge: '近期'));
            if (quickFiles.length >= 5) break;
          }
        }
      }
    }

    if (quickFiles.length < 5 && !snap.isTemporaryChat) {
      for (final p in ctrl.getCachedMentionFilePaths()) {
        if (seen.add(p)) {
          quickFiles.add((path: p, badge: ''));
          if (quickFiles.length >= 5) break;
        }
      }
    }
    if (quickFiles.length < 5) {
      for (final p in _getFlattenedFilePaths(snap.workspaceFiles)) {
        if (seen.add(p)) {
          quickFiles.add((path: p, badge: ''));
          if (quickFiles.length >= 5) break;
        }
      }
    }

    final referenced = _currentlyReferencedCleanPaths();
    return GrassBagLongPressMenuSpec(
      headerTitle: snap.isTemporaryChat ? '快捷引用沙箱文件' : '快捷引用工作区文件',
      headerSubtitle: quickFiles.isEmpty
          ? (snap.isTemporaryChat ? '当前临时沙箱暂无可引用文件' : '松开可搜索全部文件与会话')
          : '滑动松手直接插入原子文件块',
      menuWidth: 262.0,
      preferAbove: true,
      items: [
        for (final f in quickFiles)
          () {
            final slash = f.path.lastIndexOf('/');
            final base = slash >= 0 ? f.path.substring(slash + 1) : f.path;
            final dir = slash > 0 ? f.path.substring(0, slash) : '';
            final isPicked = referenced.contains(f.path);
            return GrassBagContextMenuItem(
              label: base,
              subtitle: dir.isNotEmpty ? dir : null,
              icon: previewFileIcon(f.path),
              selected: isPicked,
              accentColor: t.primary,
              badge: isPicked ? '已引用' : (f.badge.isNotEmpty ? f.badge : null),
              onTap: () {
                if (!mounted || _editorScope(ref.read(appProvider)) != scope) return;
                if (_plusOpen) _setPlusOpen(false);
                final tc = _tokenController;
                if (tc != null) {
                  if (isPicked) {
                    tc.removeTokensMatchingPath(f.path);
                  } else {
                    tc.insertInlineToken(ComposerInlineToken(kind: 'file', path: f.path));
                  }
                  setState(() {
                    _hasText = widget.controller.text.trim().isNotEmpty;
                  });
                  _flushDraftSync();
                  widget.focusNode.requestFocus();
                } else {
                  _applyExternalComposerInsert(
                    ComposerExternalInsert(
                      seq: 0,
                      filePath: f.path,
                      kind: 'file',
                      insertIntoText: true,
                      requestFocus: true,
                    ),
                  );
                }
              },
            );
          }(),
        GrassBagContextMenuItem(
          label: snap.isTemporaryChat ? '搜索沙箱文件 (@)…' : '搜索文件、目录与历史对话 (@)…',
          icon: CupertinoIcons.search,
          dividerBefore: quickFiles.isNotEmpty,
          onTap: () {
            if (mounted && _editorScope(ref.read(appProvider)) == scope) {
              _triggerQuickInsertToken('@');
            }
          },
        ),
      ],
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

    final activeEntry = snap.selectedModelEntry;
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
    final items = <GrassBagContextMenuItem>[
      if (supportsReasoning) ..._buildEffortMenuItems(snap, activeEntry, t),
    ];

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

    final shortCounts = <String, int>{};
    for (final m in otherModels) {
      shortCounts[m.shortLabel] = (shortCounts[m.shortLabel] ?? 0) + 1;
    }
    for (var i = 0; i < otherModels.length; i++) {
      final m = otherModels[i];
      final provLabel = m.providerName.isNotEmpty ? m.providerName : m.providerId;
      final needsProviderBadge =
          (shortCounts[m.shortLabel] ?? 0) > 1 || m.providerId != activeEntry.providerId;
      items.add(
        GrassBagContextMenuItem(
          label: m.shortLabel,
          icon: m.supportsReasoning ? CupertinoIcons.sparkles : CupertinoIcons.cube_box,
          badge: needsProviderBadge && provLabel.isNotEmpty
              ? provLabel
              : (m.supportsReasoning ? '推理' : null),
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
          ? '${providerTag.isNotEmpty ? '$providerTag · ' : ''}选择思考深度'
          : (providerTag.isNotEmpty ? '$providerTag · 快捷切换模型' : '快捷切换模型'),
      menuWidth: 252.0,
      preferAbove: true,
      items: items,
    );
  }

  GrassBagLongPressMenuSpec _buildPlusLongPressMenu(BuildContext context) {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = snap.composerPermission;
    final stagedPermission = ordinaryStagedPermissionCopy(snap);
    final isMobileCameraCapable = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);

    return GrassBagLongPressMenuSpec(
      headerTitle: '快捷操作与模式',
      menuWidth: 256.0,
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
          icon: CupertinoIcons.list_bullet_indent,
          selected: snap.planMode,
          accentColor: t.dusk,
          badge: snap.planMode ? '已开启' : null,
          onTap: () => unawaited(ctrl.setPlanMode(!snap.selectedPlanMode)),
        ),
        GrassBagContextMenuItem(
          label: snap.isTemporaryChat ? '引用沙箱文件 (@)' : '引用工作区文件 (@)',
          icon: CupertinoIcons.at,
          onTap: () => _triggerQuickInsertToken('@'),
        ),
        GrassBagContextMenuItem(
          label: '操作权限 · ${stagedPermission?.current ?? perm.name}',
          subtitle: stagedPermission?.next,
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
        if (snap.speechConfigured || GrassBagNativeBridge.instance.hasNativeChannel)
          GrassBagContextMenuItem(
            label: '语音输入',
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
    VoidCallback? onBeforeSubmitAction,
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
        menuWidth: 244.0,
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '插话引导',
            icon: CupertinoIcons.arrow_turn_down_right,
            selected: busyMode == 'steer',
            badge: busyMode == 'steer' ? '默认' : null,
            onTap: () {
              onBeforeSubmitAction?.call();
              unawaited(_submit(mode: 'steer'));
            },
          ),
          GrassBagContextMenuItem(
            label: '本轮后排队',
            icon: CupertinoIcons.text_append,
            selected: busyMode != 'steer',
            badge: busyMode != 'steer' ? '默认' : null,
            onTap: () {
              onBeforeSubmitAction?.call();
              unawaited(_submit(mode: 'queue'));
            },
          ),
          GrassBagContextMenuItem(
            label: '打断并改问',
            icon: CupertinoIcons.stop_circle_fill,
            // Non-destructive warning accent so 1-motion hold-slide-release commits cleanly!
            accentColor: t.warn,
            dividerBefore: true,
            onTap: () {
              onBeforeSubmitAction?.call();
              unawaited(_submit(mode: 'interrupt'));
            },
          ),
          GrassBagContextMenuItem(
            label: busyMode == 'steer' ? '默认点按改为排队' : '默认点按改为插话',
            icon: CupertinoIcons.arrow_2_squarepath,
            dividerBefore: true,
            onTap: () {
              final next = busyMode == 'steer' ? 'queue' : 'steer';
              unawaited(ctrl.setBusyEnterMode(next));
              ctrl.showToast(
                next == 'steer' ? '默认点按已改为：插话引导' : '默认点按已改为：本轮后排队',
                tone: ToastTone.info,
              );
            },
          ),
          if (snap.turns.any((turn) => turn.userMessage != null))
            GrassBagContextMenuItem(
              label: '停止并撤回上条消息',
              icon: CupertinoIcons.arrow_uturn_left,
              accentColor: t.primary,
              dividerBefore: true,
              onTap: () {
                onBeforeSubmitAction?.call();
                _flushDraftSync();
                final targetTurn =
                    snap.turns.where((turn) => turn.userMessage != null).lastOrNull;
                if (targetTurn != null) {
                  unawaited(ctrl.recallTurn(targetTurn));
                }
              },
            ),
          GrassBagContextMenuItem(
            label: '仅停止当前生成',
            icon: CupertinoIcons.stop_fill,
            accentColor: t.err,
            onTap: () {
              onBeforeSubmitAction?.call();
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
        menuWidth: 244.0,
        preferAbove: true,
        items: [
          GrassBagContextMenuItem(
            label: '立即发送',
            icon: CupertinoIcons.arrow_up_circle_fill,
            accentColor: t.primary,
            onTap: () => unawaited(_submit()),
          ),
          if (!snap.planMode)
            GrassBagContextMenuItem(
              label: '以计划模式发送',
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
            label: '展开长文编辑器',
            icon: CupertinoIcons.arrow_up_left_arrow_down_right,
            dividerBefore: true,
            onTap: _openExpandedComposerSheet,
          ),
          GrassBagContextMenuItem(
            label: snap.enterToSend ? '回车发送：已开启' : '回车发送：已关闭',
            icon: CupertinoIcons.return_icon,
            selected: snap.enterToSend,
            badge: snap.enterToSend ? '开' : '关',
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
            label: '清空当前草稿',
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
      menuWidth: 236.0,
      items: [
        GrassBagContextMenuItem(
          label: '粘贴剪贴板内容',
          icon: CupertinoIcons.doc_on_clipboard,
          onTap: () => unawaited(_pasteClipboardIntoComposer()),
        ),
        if (snap.speechConfigured || GrassBagNativeBridge.instance.hasNativeChannel)
          GrassBagContextMenuItem(
            label: '语音输入',
            icon: CupertinoIcons.mic_fill,
            onTap: _openVoiceInput,
          ),
        GrassBagContextMenuItem(
          label: snap.enterToSend ? '回车发送：已开启' : '回车发送：已关闭',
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
          onTap: () => unawaited(ctrl.setPlanMode(!snap.selectedPlanMode)),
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
      title: '已放行命令前缀',
      subtitle: '匹配前缀的命令在本会话内自动放行',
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
                '暂无已放行的命令前缀。',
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
  bool _draftScopeWasTemporary = false;

  DraftWrite? _debouncedDraft;

  bool _finishDraftSync() {
    _draftSyncTimer?.cancel();
    _draftSyncTimer = null;
    _hasUnsyncedDraftEdit = false;
    final writer = _debouncedDraft;
    _debouncedDraft = null;
    return writer == null || writer.finish();
  }

  void _flushPendingDraftToOutgoingScope() {
    // A confirmed deletion or a replacement host revokes the writer before
    // this listener fires. A private edit never gets an ordinary writer.
    final writer = _debouncedDraft;
    if (_hasUnsyncedDraftEdit && !_draftScopeWasTemporary && writer != null && writer.current) {
      final edit = widget.editingContextNotifier?.value;
      ref.read(appProvider.notifier).finishOrdinaryDraft(writer, edit?.stashedDraft ?? _serializedDraftText());
    }
    _finishDraftSync();
  }

  void _setControllerDraftSafely(
    String draft, {
    bool resetTokens = false,
    bool resetSessionLabels = false,
  }) {
    _finishDraftSync();
    if (resetSessionLabels) {
      _tokenController?.clearSessionLabels();
    }
    if (resetTokens) {
      _tokenController?.clearInlineTokens();
      if (draft.isEmpty && widget.controller.text.isEmpty) {
        var refsPruned = false;
        if (_pickedReferences.isNotEmpty) {
          final beforeLen = _pickedReferences.length;
          _pickedReferences.removeWhere((r) => !_isDetachedReference(r));
          refsPruned = _pickedReferences.length != beforeLen;
        }
        if (_hasText || refsPruned || _pastedCodeOfferRange != null) {
          if (mounted) {
            setState(() {
              _hasText = false;
              _pastedCodeOfferRange = null;
            });
          } else {
            _hasText = false;
            _pastedCodeOfferRange = null;
          }
        }
        return;
      }
    } else if (_serializedDraftText() == draft && widget.controller.text.isEmpty == draft.isEmpty) {
      return;
    }
    _suppressDraftSync = true;
    try {
      _setControllerTextHydrated(draft);
    } finally {
      _suppressDraftSync = false;
    }
    _lastObservedRawLen = widget.controller.text.length;
    final nextHasText = widget.controller.text.trim().isNotEmpty;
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
    if (nextHasText != _hasText || refsPruned || _pastedCodeOfferRange != null) {
      setState(() {
        _hasText = nextHasText;
        _pastedCodeOfferRange = null;
      });
    }
  }

  void _flushDraftSync() {
    if (!_finishDraftSync()) return;
    if (!mounted || widget.editingContextNotifier?.value != null) return;
    final serialized = _serializedDraftText();
    final ctrl = ref.read(appProvider.notifier);
    if (ctrl.getComposerDraftForActiveHost() != serialized) {
      ctrl.setComposerDraftForActiveHost(serialized);
    }
  }

  /// Only rebuilds when empty <-> non-empty OR `/` / `@` trigger state changes,
  /// keeping normal typing at zero unnecessary glass rebuilds or map clones!
  void _onTextChanged() {
    if (_suppressDraftSync) return;
    final val = widget.controller.value;
    final selectionOnly = _lastQueueEditorText != null && val.text == _lastQueueEditorText;
    if (_lastQueueEditorText != null && !selectionOnly) {
      _queueEditRevision++;
      _lastQueueEditorText = val.text;
    }
    final nowComposing = val.composing.isValid && !val.composing.isCollapsed;
    final compositionChanged = _wasImeComposing != nowComposing;
    if (_wasImeComposing && !nowComposing) {
      _lastImeComposingEndMs = DateTime.now().millisecondsSinceEpoch;
    }
    _wasImeComposing = nowComposing;
    var raw = val.text;

    // Detect single-step paste (delta >= 4 chars outside IME composing):
    // 1) Auto-hydrate any pasted `@path/to/file.dart(:L10-L25)?` outside backticks into atomic pills!
    // 2) Offer non-intrusive 1-tap `</> 包裹代码块` when pasting unfenced multi-line code/logs!
    final lenDelta = raw.length - _lastObservedRawLen;
    _lastObservedRawLen = raw.length;
    if (!nowComposing && lenDelta >= 4) {
      final tc = _tokenController;
      final endOff = val.selection.isValid
          ? val.selection.extentOffset.clamp(0, raw.length)
          : raw.length;
      final approxStart = (endOff - lenDelta).clamp(0, endOff);
      final insertedSlice = raw.substring(approxStart, endOff);
      if (tc != null && (insertedSlice.contains('@') || insertedSlice.contains('＠'))) {
        final hydratedSlice = tc.hydrateSerializedString(
          insertedSlice,
          knownWorkspacePaths: _knownWorkspacePathSet(),
        );
        if (hydratedSlice != insertedSlice) {
          final updated = raw.replaceRange(approxStart, endOff, hydratedSlice);
          final nextCursor = (approxStart + hydratedSlice.length).clamp(0, updated.length);
          _suppressDraftSync = true;
          try {
            tc.value = TextEditingValue(
              text: updated,
              selection: TextSelection.collapsed(offset: nextCursor),
            );
          } finally {
            _suppressDraftSync = false;
          }
          raw = updated;
          _lastObservedRawLen = raw.length;
        }
      }
      final pastedLines = '\n'.allMatches(insertedSlice).length + 1;
      if ((pastedLines >= 5 || insertedSlice.length >= 240) && !raw.contains('```')) {
        final nextRange = TextRange(
          start: approxStart,
          end: endOff.clamp(approxStart, raw.length),
        );
        if (_pastedCodeOfferRange != nextRange) {
          setState(() => _pastedCodeOfferRange = nextRange);
        }
      }
    } else if (_pastedCodeOfferRange != null && (raw.isEmpty || raw.contains('```'))) {
      setState(() => _pastedCodeOfferRange = null);
    }

    if (_clearedDraftUndo != null && raw.isNotEmpty) {
      _clearedUndoTimer?.cancel();
      setState(() => _clearedDraftUndo = null);
    }
    // Debounce draft persistence sync (400ms) so fast typing never clones host draft maps
    // or churns persistence timers on every single keystroke. Skip while editing an earlier
    // turn so the user's stashed unsent draft is NEVER overwritten by the edited message!
    // Cursor and focus changes in a pending send aren't new draft edits.
    if (!selectionOnly && widget.editingContextNotifier?.value == null) {
      _draftSyncTimer?.cancel();
      final snap = ref.read(appProvider);
      final draftHostId = snap.activeHostId;
      final draftSessionId = snap.activeSessionId;
      final draftRenderGen = snap.sessionRenderGen;
      _draftScopeWasTemporary = snap.isTemporaryChat;
      _draftScopeHostId = draftHostId;
      _draftScopeSessionId = draftSessionId;
      final ctrl = ref.read(appProvider.notifier);
      final scope = ctrl.activeDraftScope;
      if (scope != _debouncedDraft?.scope || _debouncedDraft?.current == false) {
        _debouncedDraft?.finish();
        _debouncedDraft = scope == null ? null : ctrl.draftSaves.claim(scope);
      }
      if (scope != null && ctrl.draftSaves.failed(scope)) {
        // While a failed save is visible, a retry can complete even before
        // the typing debounce. Advance the revision in memory now so a stale
        // success can't dismiss this warning. Disk writes remain debounced.
        _flushDraftSync();
      } else {
        _hasUnsyncedDraftEdit = true;
        _draftSyncTimer = Timer(const Duration(milliseconds: 400), () {
          if (!mounted || widget.editingContextNotifier?.value != null) return;
          final cur = ref.read(appProvider);
          if (cur.activeHostId != draftHostId || cur.sessionRenderGen != draftRenderGen) {
            return;
          }
          _flushDraftSync();
        });
      }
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
      final tc = _tokenController;
      _pickedReferences.removeWhere((r) {
        if (_isDetachedReference(r)) return false;
        final p = (r['path'] ?? '').toString();
        if (p.isEmpty) return true;
        if (tc != null) {
          return !tc.containsReferencePath(p) && !raw.contains('@$p') && !raw.contains('＠$p');
        }
        return !raw.contains('@$p') && !raw.contains('＠$p');
      });
      refsPruned = _pickedReferences.length != beforeLen;
    }

    final triggerVisibilityOrKindChanged = nextTrigger != _mentionTrigger;
    final queryChanged = nextQuery != _mentionQuery;
    final startChanged = nextStart != _mentionStartOffset;
    if (compositionChanged || nextHasText != _hasText || triggerVisibilityOrKindChanged || refsPruned) {
      if (triggerVisibilityOrKindChanged || queryChanged) {
        _activeSuggestionIdxNotifier.value = 0;
      }
      if (triggerVisibilityOrKindChanged) {
        _mentionCategory = 'all';
        _multiPickedInSession = 0;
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

  /// Toggles a file/folder/session reference inside the composer WITHOUT closing the `@`
  /// popover so users can rapidly multi-pick several context items in one trip!
  void _toggleMultiPickReference(Map<String, String> refItem) {
    final rawPath = (refItem['path'] ?? '').trim();
    if (rawPath.isEmpty) return;
    HapticFeedback.selectionClick();
    final kind = refItem['kind'] ?? 'file';
    final label = refItem['label'];
    final isSess = kind == 'session';
    final isFolder = kind == 'folder' || (!isSess && rawPath.endsWith('/'));
    final lineSuffix =
        ChatComposerDock.splitMentionQueryAndLineAnchor(_mentionQuery).lineSuffix;
    final effectivePath = (!isSess && !isFolder && lineSuffix.isNotEmpty && !rawPath.contains(':L'))
        ? '$rawPath$lineSuffix'
        : rawPath;

    final tc = _tokenController;
    _suppressDraftSync = true;
    try {
      if (tc != null) {
        if (tc.containsReferencePath(effectivePath)) {
          final beforeCursor = tc.value.selection.isValid ? tc.value.selection.extentOffset : 0;
          final beforeLen = tc.value.text.length;
          tc.removeTokensMatchingPath(effectivePath);
          final lenDiff = beforeLen - tc.value.text.length;
          if (_mentionStartOffset >= 0 && lenDiff > 0 && beforeCursor >= _mentionStartOffset) {
            _mentionStartOffset = math.max(0, _mentionStartOffset - lenDiff);
          }
          if (_multiPickedInSession > 0) _multiPickedInSession--;
        } else {
          final tok = ComposerInlineToken(
            kind: isSess ? 'session' : (isFolder ? 'folder' : 'file'),
            path: effectivePath,
            label: label,
          );
          final sentinel = tc.charForToken(tok);
          final val = tc.value;
          final raw = val.text;
          final cursor = val.selection.isValid
              ? val.selection.extentOffset.clamp(0, raw.length)
              : raw.length;
          final insertAt = (_mentionStartOffset >= 0 && _mentionStartOffset <= raw.length)
              ? _mentionStartOffset
              : cursor;
          final nextText = raw.replaceRange(insertAt, insertAt, sentinel);
          final nextCursor = (cursor >= insertAt ? cursor + sentinel.length : cursor)
              .clamp(0, nextText.length);
          if (_mentionStartOffset >= insertAt) {
            _mentionStartOffset += sentinel.length;
          }
          tc.value = TextEditingValue(
            text: nextText,
            selection: TextSelection.collapsed(offset: nextCursor),
          );
          _multiPickedInSession++;
        }
      } else {
        final already = _pickedReferences.any((r) => r['path'] == effectivePath);
        if (already) {
          _pickedReferences.removeWhere((r) => r['path'] == effectivePath);
          if (_multiPickedInSession > 0) _multiPickedInSession--;
        } else {
          _pickedReferences.add({
            'kind': kind,
            'path': effectivePath,
            if (label != null && label.isNotEmpty) 'label': label,
            'detached': true,
          });
          _multiPickedInSession++;
        }
      }
    } finally {
      _suppressDraftSync = false;
    }
    _lastObservedRawLen = widget.controller.text.length;
    setState(() {
      _hasText = widget.controller.text.trim().isNotEmpty || _pickedReferences.isNotEmpty;
    });
    _suggestionTickNotifier.value++;
    _flushDraftSync();
  }

  void _drillIntoMentionFolder(String folderPath) {
    HapticFeedback.selectionClick();
    final cleanFolder = folderPath.endsWith('/') ? folderPath : '$folderPath/';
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
    if (start < 0) return;
    final tokenEnd = _findTokenEnd(raw, cursor);
    final replaceWith = '@$cleanFolder';
    final updated = raw.replaceRange(start, tokenEnd, replaceWith);
    final nextOffset = (start + replaceWith.length).clamp(0, updated.length);
    _dismissedTokenStart = null;
    _dismissedTrigger = null;
    widget.controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: nextOffset),
    );
    if (!widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
  }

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
        _slashInsertedTempPrefix = false;
        widget.controller.value = TextEditingValue(
          text: updated,
          selection: TextSelection.collapsed(offset: nextOffset),
        );
        if (executeImmediately && afterToken.trim().isEmpty) {
          unawaited(_submit());
        }
      } else if (activeTrigger == '@') {
        final kind = refItem?['kind'] ?? 'file';
        final isSessionRef = kind == 'session';
        final isFolderRef = kind == 'folder' || (!isSessionRef && replacement.endsWith('/'));
        final lineSuffix =
            ChatComposerDock.splitMentionQueryAndLineAnchor(_mentionQuery).lineSuffix;
        final effectiveReplacement = (!isSessionRef &&
                !isFolderRef &&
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
        final tc = _tokenController;
        if (tc != null) {
          final tok = ComposerInlineToken(
            kind: isSessionRef ? 'session' : (isFolderRef ? 'folder' : 'file'),
            path: isSessionRef ? (refItem?['path'] ?? effectiveReplacement) : effectiveReplacement,
            label: refItem?['label'],
          );
          if (start >= 0 && start <= cursor) {
            final tokenEnd = _findTokenEnd(raw, cursor);
            tc.insertInlineToken(tok, replaceStart: start, replaceEnd: tokenEnd);
          } else {
            tc.insertInlineToken(tok);
          }
        } else {
          if (start >= 0 && start <= cursor) {
            final tokenEnd = _findTokenEnd(raw, cursor);
            final afterToken = raw.substring(tokenEnd);
            if (isSessionRef) {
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
                'kind': kind,
                'path': path,
                if (refItem['label']?.isNotEmpty == true) 'label': refItem['label'],
                if (isSessionRef) 'detached': true,
              });
            }
          }
        }
      }
    } finally {
      _suppressMentionReopen = false;
    }
    _lastObservedRawLen = widget.controller.text.length;
    setState(() {
      _hasText = widget.controller.text.trim().isNotEmpty;
      _dismissedTokenStart = null;
      _dismissedTrigger = null;
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
      _mentionCategory = 'all';
      _multiPickedInSession = 0;
      _loadingRefs = false;
      _remoteRefs = const [];
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
    _flushDraftSync();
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
        _slashInsertedTempPrefix = false;
      } else if (raw.trim().isEmpty) {
        next = '/';
        _slashInsertedTempPrefix = true;
      } else {
        next = '/ $raw';
        _slashInsertedTempPrefix = true;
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

  GrassBagLongPressMenuSpec? _buildStopOrbLongPressMenu(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    if (snap.isStopping || (!snap.isStreaming && snap.turns.isEmpty)) {
      return null;
    }
    final latestUserTurn = snap.turns.where((turn) => turn.userMessage != null).lastOrNull;
    return GrassBagLongPressMenuSpec(
      headerTitle: '停止选项',
      menuWidth: 236.0,
      preferAbove: true,
      items: [
        if (latestUserTurn != null)
          GrassBagContextMenuItem(
            label: '停止并撤回本轮消息',
            icon: CupertinoIcons.arrow_uturn_left,
            accentColor: t.primary,
            onTap: () {
              _flushDraftSync();
              unawaited(ctrl.recallTurn(latestUserTurn));
            },
          ),
        GrassBagContextMenuItem(
          label: '仅停止当前生成',
          icon: CupertinoIcons.stop_fill,
          accentColor: t.err,
          dividerBefore: latestUserTurn != null,
          onTap: () {
            _flushDraftSync();
            ctrl.cancelStreaming();
          },
        ),
      ],
    );
  }

  void _applyExternalComposerInsert(ComposerExternalInsert cmd) {
    if (_lastQueueEditorText != null) _queueEditRevision++;
    final recall = cmd.queueRecall;
    var draft = cmd.hydrateDraftText;
    var references = cmd.hydrateReferences;
    if (recall != null) {
      final scope = recall.scope;
      if (ref.read(appProvider).queueScope != scope) return;
      final edit = widget.editingContextNotifier?.value;
      final live = _serializedDraftText();
      // The debounced controller draft can be older than the editor, including
      // when the user just deleted all text. Never merge a different scope or
      // the text of a previous turn currently being edited.
      final unsynced = _hasUnsyncedDraftEdit &&
          _draftScopeHostId == scope.host &&
          _draftScopeSessionId == scope.session &&
          _draftScopeWasTemporary == scope.temporary;
      if (edit != null || unsynced) {
        draft = appendQueueDraftText(edit?.stashedDraft ?? live, recall.addition);
        ref.read(appProvider.notifier).setComposerDraftForScope(scope.host, scope.session, draft);
      }
      references = [
        if (edit == null) ..._collectActiveReferencesForSend(live) else ..._stashedPickedReferences,
        ...cmd.hydrateReferences,
      ];
      if (edit != null) _activeQuote = _stashedQuote;
    }
    _invalidateSubmittedDraft();
    if (_plusOpen) _setPlusOpen(false);
    if (cmd.exitEditMode && widget.editingContextNotifier?.value != null) {
      _hadEditingContext = false;
      _stashedPickedReferences = const [];
      _stashedQuote = null;
      widget.editingContextNotifier!.value = null;
    }
    if (draft != null) {
      _finishDraftSync();
      _suppressDraftSync = true;
      try {
        _setControllerTextHydrated(draft, knownReferences: references);
      } finally {
        _suppressDraftSync = false;
      }
      final tc = _tokenController;
      final nextPicked = <Map<String, dynamic>>[];
      final seen = <(String, String)>{};
      for (final r in references) {
        final path = (r['path'] ?? r['value'] ?? r['id'] ?? '').toString().trim();
        if (path.isEmpty) continue;
        final kind = (r['kind'] ?? r['type'] ?? 'file').toString();
        final normSessionPath =
            (kind == 'session' && !path.startsWith('session:')) ? 'session:$path' : path;
        final alreadyInline = tc != null &&
            (tc.containsReferencePath(path) || tc.containsReferencePath(normSessionPath));
        if (alreadyInline || !seen.add((kind, normSessionPath))) continue;
        nextPicked.add({
          'kind': kind,
          'path': path,
          if ((r['label'] ?? r['title'] ?? '').toString().isNotEmpty)
            'label': (r['label'] ?? r['title']).toString(),
          'detached': true,
        });
      }
      _lastObservedRawLen = widget.controller.text.length;
      setState(() {
        _pickedReferences
          ..clear()
          ..addAll(nextPicked);
        _hasText = widget.controller.text.trim().isNotEmpty;
        if (cmd.clearQuote && (cmd.quoteText == null || cmd.quoteText!.trim().isEmpty)) {
          _activeQuote = null;
        }
      });
    } else if (cmd.clearQuote && (cmd.quoteText == null || cmd.quoteText!.trim().isEmpty)) {
      setState(() => _activeQuote = null);
    }
    if (cmd.filePath != null && cmd.filePath!.trim().isNotEmpty) {
      final path = cmd.filePath!.trim();
      final isSess = cmd.kind == 'session';
      final isFolder = cmd.kind == 'folder' || (!isSess && path.endsWith('/'));
      final tc = _tokenController;
      if (tc != null && cmd.insertIntoText) {
        if (!tc.containsReferencePath(path)) {
          _suppressMentionReopen = true;
          try {
            tc.insertInlineToken(
              ComposerInlineToken(
                kind: isSess ? 'session' : (isFolder ? 'folder' : 'file'),
                path: isSess && !path.startsWith('session:') ? 'session:$path' : path,
                label: cmd.fileLabel,
              ),
            );
          } finally {
            _suppressMentionReopen = false;
          }
        }
      } else {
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
      }
      _lastObservedRawLen = widget.controller.text.length;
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
        if (mounted && (recall == null || ref.read(appProvider).queueScope == recall.scope)) {
          widget.focusNode.requestFocus();
        }
      });
    }
  }

  List<String> _getFlattenedFilePaths(List<WorkspaceFileNode> nodes) {
    if (identical(_cachedWorkspaceFilesRef, nodes)) {
      return _cachedFlatFilePaths;
    }
    final out = <String>[];
    final dirs = <String>{};
    void walk(List<WorkspaceFileNode> list) {
      for (final n in list) {
        if (n.isDir) {
          final dp = n.path.trim();
          if (dp.isNotEmpty) {
            dirs.add(dp.endsWith('/') ? dp : '$dp/');
          }
        } else {
          out.add(n.path);
          final slash = n.path.lastIndexOf('/');
          if (slash > 0) {
            dirs.add('${n.path.substring(0, slash)}/');
          }
        }
        if (n.children.isNotEmpty) walk(n.children);
      }
    }
    walk(nodes);
    _cachedWorkspaceFilesRef = nodes;
    _cachedFlatFilePaths = out;
    _cachedFolderPaths = dirs.toList(growable: false);
    return out;
  }

  List<String> _getWorkspaceFolderPaths(
    List<WorkspaceFileNode> nodes,
    Iterable<String> extraFilePaths,
  ) {
    _getFlattenedFilePaths(nodes);
    final dirs = <String>{..._cachedFolderPaths};
    for (final fp in extraFilePaths) {
      var slash = fp.lastIndexOf('/');
      var depthGuard = 0;
      while (slash > 0 && depthGuard++ < 3) {
        dirs.add('${fp.substring(0, slash)}/');
        slash = fp.lastIndexOf('/', slash - 1);
      }
    }
    final sorted = dirs.toList()
      ..sort((a, b) {
        final aDepth = '/'.allMatches(a).length;
        final bDepth = '/'.allMatches(b).length;
        final byDepth = aDepth.compareTo(bDepth);
        return byDepth != 0 ? byDepth : a.compareTo(b);
      });
    return sorted;
  }

  void _onFocusChanged() {
    if (widget.focusNode.hasFocus) {
      if (_plusOpen) _setPlusOpen(false);
    } else {
      // Losing focus during a POST must not save the visually cleared
      // editor over its still-unconfirmed draft.
      if (!_submitting || _hasUnsyncedDraftEdit) _flushDraftSync();
      // Popover hygiene: dismiss open mention popover cleanly on composer blur.
      if (_mentionTrigger != null) {
        _refDebounceTimer?.cancel();
        _refReqSeq++;
        setState(() {
          _mentionTrigger = null;
          _mentionQuery = '';
          _mentionStartOffset = -1;
          _loadingRefs = false;
          _remoteRefs = const [];
        });
        _activeSuggestionIdxNotifier.value = 0;
        _syncSuggestionsNotifier(false);
      }
    }
  }

  // A rollback is owned by that single POST only until the first new edit.
  // Revision, not text equality, distinguishes a deliberate same-text draft
  // (even delete + retype inside the 400ms persistence debounce).
  int _queueEditRevision = 0;
  QueueReceipt? _restoredQueueReceipt;
  String? _lastQueueEditorText;

  void _invalidateSubmittedDraft() {
    if (_lastQueueEditorText == null || _debouncedDraft != null) return;
    final ctrl = ref.read(appProvider.notifier);
    final scope = ctrl.activeDraftScope;
    // An attachment list can also change because navigation has just
    // restored another host's list, before the composer listener runs.
    final snap = ref.read(appProvider);
    if (scope != null && snap.activeHostId == _draftScopeHostId &&
        snap.activeSessionId == _draftScopeSessionId) {
      ctrl.draftSaves.supersede(scope);
    }
  }

  void _releaseRestoredQueue() {
    _restoredQueueReceipt?.detach();
    _restoredQueueReceipt = null;
    _lastQueueEditorText = null;
  }

  void _watchRestoredQueue(
    QueueReceipt receipt,
    ChatQueueScope scope, {
    required bool ownsRollback,
  }) {
    _restoredQueueReceipt = receipt;
    _lastQueueEditorText = widget.controller.text;
    final revision = _queueEditRevision;
    final quote = _activeQuote;
    final refs = List.of(_pickedReferences);
    final attachments = ref.read(appProvider).pendingAttachments;
    receipt.onLateAcceptance(() {
      if (!mounted || !identical(receipt, _restoredQueueReceipt)) return;
      _releaseRestoredQueue();
      final snap = ref.read(appProvider);
      final ctrl = ref.read(appProvider.notifier);
      if (snap.queueScope != scope) return;
      if (receipt.warningId != null && receipt.warningId == snap.toast?.id) ctrl.dismissToast();
      if (!ownsRollback || !receipt.ownsDraft || revision != _queueEditRevision ||
          widget.editingContextNotifier?.value != null ||
          !identical(quote, _activeQuote) || !listEquals(refs, _pickedReferences) ||
          !listEquals(attachments, snap.pendingAttachments) ||
          ctrl.getComposerDraftForActiveHost() != _serializedDraftText()) {
        return;
      }
      if (attachments.isNotEmpty) ctrl.setPendingAttachments(const []);
      _setControllerDraftSafely('');
      setState(() {
        _pickedReferences.clear();
        _activeQuote = null;
      });
      ctrl.setComposerDraftForScope(scope.host, scope.session, '');
      ctrl.showToast('主机已确认接收，无需重发', tone: ToastTone.info);
    });
  }

  void _resetTransientComposerUi({bool clearSessionLabels = false}) {
    _releaseRestoredQueue();
    final ctrl = ref.read(appProvider.notifier);
    final scope = ctrl.activeDraftScope;
    if (scope != null && ctrl.draftSaves.hasWriter(scope)) {
      _lastQueueEditorText = widget.controller.text;
    }
    _sendTapGuard?.cancel();
    _refDebounceTimer?.cancel();
    _refReqSeq++;
    _clearedUndoTimer?.cancel();
    _clearedUndoTimer = null;
    _clearedDraftUndo = null;
    _pickedReferences.clear();
    _stashedPickedReferences = const [];
    _activeQuote = null;
    _stashedQuote = null;
    _hadEditingContext = false;
    _cachedWorkspaceFilesRef = null;
    _cachedFlatFilePaths = const [];
    _cachedFolderPaths = const [];
    _mentionCategory = 'all';
    _multiPickedInSession = 0;
    _pastedCodeOfferRange = null;
    _dismissedTokenStart = null;
    _dismissedTrigger = null;
    _loadingRefs = false;
    _compactNudgeDismissed = false;
    _takeoverCollapsed = false;
    _awaitingEditAttachments = false;
    final wasPlusOpen = _plusOpen;
    _plusOpen = false;
    if (widget.plusOpenNotifier?.value == true) {
      widget.plusOpenNotifier!.value = false;
    }
    if (wasPlusOpen) {
      widget.onPlusOpenChanged?.call(false);
    }
    _tokenController?.clearInlineTokens(retainActiveInText: true);
    if (clearSessionLabels) {
      _tokenController?.clearSessionLabels();
    }
    _undoCtrl.value = UndoHistoryValue.empty;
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
    // Native commands and hardware Enter already guard marked text. Also
    // protect taps, long-press menu choices and the expanded editor.
    final composition = widget.controller.value.composing;
    if (_submitting || _awaitingEditAttachments || (composition.isValid && !composition.isCollapsed)) return;
    final edit = widget.editingContextNotifier?.value;
    final pendingEditHydration = edit?.pendingAttachmentsHydration;
    if (pendingEditHydration != null) {
      // Reserve the submit before the first await. Enter and pointer-up can
      // otherwise both resume with the same attachment (even if text cleared).
      final scope = _editorScope(ref.read(appProvider));
      final value = widget.controller.value;
      _awaitingEditAttachments = true;
      List<ComposerAttachment> hydrated = const [];
      try {
        hydrated = await pendingEditHydration.timeout(
          const Duration(seconds: 4),
          onTimeout: () => const <ComposerAttachment>[],
        );
      } catch (_) {
        // Preserve the existing text-only fallback on a failed restore.
      } finally {
        _awaitingEditAttachments = false;
      }
      if (!mounted || _submitting || scope != _editorScope(ref.read(appProvider)) ||
          !identical(edit, widget.editingContextNotifier?.value) || widget.controller.value != value) {
        return;
      }
      if (hydrated.isNotEmpty && ref.read(appProvider).pendingAttachments.isEmpty) {
        ref.read(appProvider.notifier).setPendingAttachments(hydrated);
      }
    }
    final rawText = _serializedDraftText();
    final wireBodyText = _serializedWirePromptText().trim();
    final text = rawText.trim();
    final appSnapshot = ref.read(appProvider);
    final hasAtt = appSnapshot.pendingAttachments.isNotEmpty;
    if (text.isEmpty && !hasAtt) return;
    final ctrl = ref.read(appProvider.notifier);

    if (appSnapshot.isStopping) {
      ctrl.showToast('正在停止上一轮生成，请稍候片刻再发送…', tone: ToastTone.info);
      return;
    }

    // Guard before clearing the editor or deferring a send through engine startup.
    if (!appSnapshot.activeHost.directMode &&
        ctrl.rejectUnverifiedTemporaryAttachments(
            hasAttachments: hasAtt, prompt: text)) {
      return;
    }

    // Pre-flight guard: preserve user's draft when local Android engine is still booting
    // or not deployed, host is connecting/reconnecting, remote host awaits auth, or connected DSH has 0 models!
    if (GrassBagNativeBridge.instance.supportsMobileContainer &&
        appSnapshot.activeHost.isLocal &&
        (appSnapshot.nativeStatusHydrated || appSnapshot.loadingSessions) &&
        !appSnapshot.nativeRuntimeStatus.engineRunning) {
      if (!appSnapshot.nativeStatusHydrated ||
          appSnapshot.nativeRuntimeStatus.engineState == 'starting' ||
          (appSnapshot.runtimeProgressPct > 0 && appSnapshot.runtimeProgressPct < 100)) {
        if (widget.editingContextNotifier?.value == null &&
            (text.isNotEmpty || appSnapshot.pendingAttachments.isNotEmpty)) {
          final bootRefs = _collectActiveReferencesForSend(text);
          final bootQuote = _activeQuote;
          final bootPrompt = (bootQuote == null || bootQuote.text.trim().isEmpty)
              ? wireBodyText
              : '${bootQuote.text.trim().split('\n').map((l) => '> $l').join('\n')}${wireBodyText.isEmpty ? '' : '\n\n$wireBodyText'}';
          if (!ctrl.queueBootDeferredPrompt(
            bootPrompt,
            mode: mode,
            references: bootRefs.isEmpty ? null : bootRefs,
          )) {
            return;
          }
          ctrl.setComposerDraftForScope(appSnapshot.activeHostId, appSnapshot.activeSessionId, '');
          _suppressDraftSync = true;
          widget.controller.clear();
          _suppressDraftSync = false;
          setState(() {
            _hasText = false;
            _activeQuote = null;
            _pastedCodeOfferRange = null;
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
        final bootRefs = _collectActiveReferencesForSend(text);
        final bootQuote = _activeQuote;
        final bootPrompt = (bootQuote == null || bootQuote.text.trim().isEmpty)
            ? wireBodyText
            : '${bootQuote.text.trim().split('\n').map((l) => '> $l').join('\n')}${wireBodyText.isEmpty ? '' : '\n\n$wireBodyText'}';
        if (!ctrl.queueBootDeferredPrompt(
          bootPrompt,
          mode: mode,
          references: bootRefs.isEmpty ? null : bootRefs,
        )) {
          return;
        }
        ctrl.setComposerDraftForScope(appSnapshot.activeHostId, appSnapshot.activeSessionId, '');
        _suppressDraftSync = true;
        widget.controller.clear();
        _suppressDraftSync = false;
        setState(() {
          _hasText = false;
          _activeQuote = null;
          _pastedCodeOfferRange = null;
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
    final startedInTempChat =
        appSnapshot.isTemporaryChat || ctrl.isEphemeralSessionId(startSessionId);
    var expectedRenderGen = appSnapshot.sessionRenderGen;
    final editCtx = widget.editingContextNotifier?.value;
    final resolvedEditTurnIdx = editCtx == null
        ? -1
        : (editCtx.turnIndex >= 0
            ? editCtx.turnIndex
            : appSnapshot.turns.indexWhere((t) => t.turnId == editCtx.turnId));
    final shouldBranchEdit = editCtx != null &&
        _editBranchResend &&
        !appSnapshot.isStreaming &&
        editCtx.canBranchOrRestart &&
        resolvedEditTurnIdx >= 0;
    final wasStreamingBeforeBranchEdit = shouldBranchEdit && appSnapshot.isStreaming;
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
    final activeRefs = _collectActiveReferencesForSend(text);
    final promptToSend = () {
      if (savedQuote == null || savedQuote.text.trim().isEmpty) return wireBodyText;
      final runes = savedQuote.text.trim().runes.toList(growable: false);
      final clipped = runes.length > 360
          ? '${String.fromCharCodes(runes.take(360))}…'
          : savedQuote.text.trim();
      final quotedLines = clipped.split('\n').map((l) => '> $l').join('\n');
      return wireBodyText.isEmpty ? quotedLines : '$quotedLines\n\n$wireBodyText';
    }();
    // Cover hardware Enter, native commands and menus as well as taps. The
    // same pointer sequence must not stop the turn that just replaced Send.
    _sendTapGuard?.cancel();
    _sendTapGuard = Timer(const Duration(milliseconds: 280), () => _sendTapGuard = null);
    _releaseRestoredQueue();
    // Persist the unconfirmed prompt BEFORE clearing the visual controller so an app kill,
    // crash, offline failure, or RPC error NEVER loses the user's draft!
    if (editCtx == null) {
      ctrl.setComposerDraftForScope(startHostId, startSessionId, rawText);
    }
    _finishDraftSync();
    _suppressDraftSync = true;
    widget.controller.clear();
    _suppressDraftSync = false;
    _lastObservedRawLen = 0;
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
      _pastedCodeOfferRange = null;
      _dismissedTokenStart = null;
      _dismissedTrigger = null;
      _mentionTrigger = null;
      _mentionQuery = '';
      _mentionStartOffset = -1;
      _mentionCategory = 'all';
      _multiPickedInSession = 0;
    });
    _activeSuggestionIdxNotifier.value = 0;
    _syncSuggestionsNotifier(false);
    if (shouldBranchEdit) {
      final editScope = ref.read(appProvider).queueScope;
      _forkingForEditSend = true;
      late final bool branched;
      try {
        final ready = !wasStreamingBeforeBranchEdit || await ctrl.stopBeforeEditing();
        if (!mounted || ref.read(appProvider).queueScope != editScope) {
          if (mounted) setState(() => _submitting = false);
          return;
        }
        branched = ready && await ctrl.branchForEditedTurn(resolvedEditTurnIdx);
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
        _setControllerTextHydrated(rawText, knownReferences: activeRefs);
        return;
      }
      expectedRenderGen = ref.read(appProvider).sessionRenderGen;
      _lastSeenRenderGen = expectedRenderGen;
      if (resolvedEditTurnIdx > 0) {
        _flushDraftSync();
      }
    }
    final submittedRevision = _queueEditRevision;
    final submittingQueue = !shouldBranchEdit && appSnapshot.isStreaming &&
        (mode == 'queue' || mode == 'steer' || mode == 'auto');
    // The visible editor and the stored pre-send draft now temporarily
    // diverge for both a normal send and a queued one.
    if (submittingQueue || editCtx == null) _lastQueueEditorText = widget.controller.text;
    final inboxGen = submittingQueue ? ctrl.inboxGeneration(startHostId, startSessionId) : 0;
    final source = editCtx == null && !startedInTempChat ? ctrl.activeDraftScope : null;
    final owner = source == null ? null : ctrl.draftSaves.claim(source);
    QueueReceipt? unconfirmed;
    late final bool delivered;
    try {
      delivered = await ctrl.sendPrompt(
        promptToSend,
        onUnconfirmedQueue: (receipt) => unconfirmed = receipt,
        mode: shouldBranchEdit ? 'auto' : mode,
        references: activeRefs.isEmpty ? null : activeRefs,
        explicitAttachments: savedAttachments.isEmpty ? null : savedAttachments,
        rawSerializedText: rawText,
        quoteText: savedQuote?.text,
        quoteSourceLabel: savedQuote?.sourceLabel,
        quoteTurnId: savedQuote?.turnId,
      );
    } catch (_) {
      owner?.finish();
      rethrow;
    }
    final pending = unconfirmed;
    final sent = delivered || pending?.accepted == true;
    if (!mounted) {
      owner?.finish();
      pending?.detach();
      return;
    }
    final curState = ref.read(appProvider);
    // The host can recycle a removed ID while our POST is still in flight.
    // Neither rollback nor success owns any draft in the replacement chat.
    final retired = submittingQueue && ctrl.inboxGeneration(startHostId, startSessionId) != inboxGen;
    final changedHost = submittingQueue && appSnapshot.hosts.any((h) => h.id == startHostId) &&
        !curState.hosts.any((h) => h.id == startHostId && h.address == appSnapshot.activeHost.address);
    if (retired || changedHost) {
      owner?.finish();
      pending?.detach();
      if (curState.activeHostId == startHostId && curState.sessionRenderGen == expectedRenderGen) {
        setState(() => _submitting = false);
      }
      return;
    }
    // `sessionRenderGen` stays invariant across Empty Chat -> `pending-session-*` -> real UUID promotion,
    // while switching sessions or hosts ALWAYS increments `sessionRenderGen` — fixing first-turn `sameScope`!
    final sameScope =
        curState.activeHostId == startHostId && curState.sessionRenderGen == expectedRenderGen;
    if (!sameScope) {
      pending?.detach();
      // User switched hosts or sessions while sending; never overwrite the new composer.
      if (startedInTempChat) {
        // Temporary chat already exited or reset: never restore or persist ephemeral prompt
        // into normal chat drafts on disk!
        return;
      }
      if (owner != null) {
        // The pre-send draft is already saved. Only this exact owner may
        // clear it; refusal never needs to prepend to a newer draft.
        final owned = sent ? ctrl.finishOrdinaryDraft(owner, '') : owner.finish();
        if (owned && ctrl.activeDraftScope == source) {
          // The user may have reopened this session during the POST.
          _lastQueueEditorText = null;
          if (sent && widget.editingContextNotifier?.value == null && _serializedDraftText() == rawText) {
            _setControllerDraftSafely('');
          }
        }
        if (!sent && rawText.isNotEmpty) {
          ctrl.showToast(
            pending != null ? '接收状态未确认，请先核对原对话和队列'
                : owned ? '原消息未发送，已保留在原会话草稿中' : '原消息未发送，新草稿未改动',
            tone: ToastTone.info,
          );
        }
        return;
      }
      if (!sent && editCtx != null && rawText.isNotEmpty) {
        // Editing a prior turn does not use the ordinary pre-send stash.
        final prevDraft = ctrl.getComposerDraftForScope(startHostId, startSessionId);
        if (prevDraft != rawText && !prevDraft.startsWith(rawText)) {
          final saved = prevDraft.trim().isEmpty ? rawText : '$rawText\n\n$prevDraft';
          ctrl.setComposerDraftForScope(startHostId, startSessionId, saved);
        }
        ctrl.showToast(
          pending == null ? '原消息未发送，已保留在原会话草稿中' : '接收状态未确认，请先核对原对话和队列',
          tone: ToastTone.info,
        );
      }
      return;
    }
    owner?.finish();
    final ownsRollback = editCtx == null && widget.controller.text.isEmpty &&
        submittedRevision == _queueEditRevision &&
        listEquals(appSnapshot.pendingAttachments, curState.pendingAttachments);
    _lastQueueEditorText = null;
    setState(() => _submitting = false);
    if (sent) {
      _tokenController?.clearInlineTokens(retainActiveInText: true);
      // A later choice can have the same filename. Retire only the
      // reference objects included in this POST, not a new selection.
      if (submittingQueue) {
        _pickedReferences.removeWhere((ref) => savedRefs.any((old) => identical(old, ref)));
      } else {
        _pickedReferences.clear();
      }
      _stashedPickedReferences = const [];
      _stashedQuote = null;
      // Server confirmed receipt: now clear the persisted pre-send draft (while keeping any
      // brand-new text the user already started typing into the composer while in flight!).
      if (editCtx == null) {
        if (!startedInTempChat && startSessionId != curState.activeSessionId) {
          ctrl.setComposerDraftForScope(startHostId, startSessionId, '');
        }
        ctrl.setComposerDraftForScope(
          startHostId,
          curState.activeSessionId,
          _serializedDraftText(),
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
            _setControllerTextHydrated(
              editCtx.stashedDraft,
              knownReferences: savedStashedRefs,
            );
          }
        }
        _flushDraftSync();
      }
      widget.onMessageSent?.call();
    } else if (rawText.isNotEmpty || savedQuote != null) {
      // Never drop user's failed prompt, quote card, or `@` refs even if they started typing while in flight!
      if (!submittingQueue || submittedRevision == _queueEditRevision) {
        _pickedReferences
          ..clear()
          ..addAll(savedRefs);
      }
      if (savedQuote != null && _activeQuote == null) {
        setState(() => _activeQuote = savedQuote);
      }
      if (editCtx != null && !shouldBranchEdit) {
        _stashedPickedReferences = savedStashedRefs;
        _stashedQuote = savedStashedQuote;
        _hadEditingContext = true;
        widget.editingContextNotifier?.value = editCtx;
      }
      if (rawText.isNotEmpty) {
        final curText = _serializedDraftText();
        final restored = curText.isEmpty || curText == rawText
            ? rawText
            : curText.startsWith('$rawText\n\n') ? curText : '$rawText\n\n$curText';
        _setControllerTextHydrated(restored, knownReferences: activeRefs);
        if (editCtx == null) {
          ctrl.setComposerDraftForScope(startHostId, curState.activeSessionId, restored);
        }
      }
    }
    if (pending != null) {
      if (!sent) {
        _watchRestoredQueue(pending, curState.queueScope, ownsRollback: ownsRollback);
      } else {
        pending.detach();
      }
    }
    if (hadFocus && mounted && !widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<List<ComposerAttachment>>(appProvider.select((s) => s.pendingAttachments), (prev, next) {
      if (listEquals(prev, next)) return;
      if (_restoredQueueReceipt != null) _queueEditRevision++;
      if (next.isNotEmpty) _invalidateSubmittedDraft();
    });
    ref.listen<String>(appProvider.select((s) => s.activeHostId), (prev, next) {
      if (prev != null && prev != next) {
        _flushPendingDraftToOutgoingScope();
        final curSnap = ref.read(appProvider);
        _draftScopeHostId = next;
        _draftScopeSessionId = curSnap.activeSessionId;
        _draftScopeWasTemporary = curSnap.isTemporaryChat;
        _setControllerDraftSafely(
          ref.read(appProvider.notifier).getComposerDraftForActiveHost(),
          resetTokens: true,
          resetSessionLabels: true,
        );
        _resetTransientComposerUi();
      }
    });
    ref.listen<bool>(appProvider.select((s) => s.isTemporaryChat), (prev, next) {
      if (prev != null && prev != next) {
        _flushPendingDraftToOutgoingScope();
        final curSnap = ref.read(appProvider);
        _draftScopeHostId = curSnap.activeHostId;
        _draftScopeSessionId = curSnap.activeSessionId;
        _draftScopeWasTemporary = next;
        _setControllerDraftSafely(
          ref.read(appProvider.notifier).getComposerDraftForActiveHost(),
          resetTokens: true,
          resetSessionLabels: !next,
        );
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
          _flushPendingDraftToOutgoingScope();
          _draftScopeHostId = curHostId;
          _draftScopeSessionId = next;
          _draftScopeWasTemporary = curSnap.isTemporaryChat;
          _setControllerDraftSafely(
            ref.read(appProvider.notifier).getComposerDraftForActiveHost(),
            resetTokens: true,
          );
          _resetTransientComposerUi();
        } else {
          _draftScopeSessionId = next;
          if (_hasUnsyncedDraftEdit && !_draftScopeWasTemporary) {
            _debouncedDraft?.finish();
            final ctrl = ref.read(appProvider.notifier);
            final scope = ctrl.activeDraftScope;
            _debouncedDraft = scope == null ? null : ctrl.draftSaves.claim(scope);
          }
        }
      }
    });
    ref.listen<int>(appProvider.select((s) => s.newChatSignal), (prev, next) {
      if (prev != null && prev != next && !_forkingForEditSend) {
        // New chat -> private chat can leave both host and session IDs
        // unchanged. Finish any old edit before hydrating the new buffer.
        _flushPendingDraftToOutgoingScope();
        final curSnap = ref.read(appProvider);
        _lastSeenRenderGen = curSnap.sessionRenderGen;
        _draftScopeWasTemporary = curSnap.isTemporaryChat;
        _setControllerDraftSafely(
          ref.read(appProvider.notifier).getComposerDraftForActiveHost(),
          resetTokens: true,
        );
        _resetTransientComposerUi();
      }
    });
    ref.listen<int>(appProvider.select((s) => s.draftHydratedSignal), (prev, next) {
      if (prev != null && prev != next) {
        // The scoped command below owns this update, including live reference
        // chips. Hydrating the text by itself first would erase those chips.
        if (ref.read(appProvider).pendingComposerInsert?.queueRecall != null) return;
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
        if (draft.isNotEmpty && draft != _serializedDraftText()) {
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
          final model = s.selectedModelEntry;
          return (
            glassTier: s.glassTier,
            editorScope: _editorScope(s),
            cleanupSupported: s.liveCapabilities?.hasFeature('chat', 'ephemeralAttachmentCleanup') == true,
            temporaryAttachmentOwner: s.isTemporaryChat && GrassBagNativeBridge.instance.isAndroidNative
                ? s.chatScope
                : null,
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
            approval: s.pendingApprovalInteractionId == null
                ? null
                : s.pendingInteractions.where((i) => i.id == s.pendingApprovalInteractionId).firstOrNull,
            pendingApprovalToolName: s.pendingApprovalToolName,
            pendingApprovalSubagentLabel: s.pendingApprovalSubagentLabel,
            activePendingInteractionCount: s.activePendingInteractionCount,
            activePendingInteractionIndex: s.activePendingInteractionIndex,
            activeQuestion: s.activeQuestion,
            questionRequest: s.activeQuestion == null
                ? null
                : s.pendingInteractions.where((i) => i.id == s.activeQuestion!.interactionId).firstOrNull,
            pendingRequests: s.pendingInteractions,
            activeCordisRequest: s.activeCordisRequest,
            contextPctHigh: s.contextPct >= 80 ? s.contextPct : 0,
            pendingAttachments: s.pendingAttachments,
            queuedMessages: s.queuedMessages,
            lastRemovedQueuedMessage: s.lastRemovedQueuedMessage,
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
            activeModelId: s.selectedModelId,
            modelShort: s.selectedModelShort,
            modelEffort: s.selectedModelEffort,
            activeEffortDepth: () {
              if (model == null || model.efforts.isEmpty) return -1;
              final curId = (s.selectedModelEffortId.isNotEmpty
                      ? s.selectedModelEffortId
                      : model.defaultEffort)
                  .trim()
                  .toLowerCase();
              final matched = model.efforts
                  .where((e) =>
                      e.id.trim().toLowerCase() == curId ||
                      (curId.isEmpty && e.zhLabel == s.selectedModelEffort))
                  .firstOrNull;
              return matched?.depthLevel ?? 2;
            }(),
            hasAvailableModels: s.hasAvailableModels,
            fallbackModelShort: model?.shortLabel ?? '',
            fallbackModelEffort: model != null
                ? (s.selectedModelEffort.isNotEmpty
                    ? s.selectedModelEffort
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
    final hitSize = _composerHitSize;
    final inset = (hitSize - 36) / 2;
    final showApproval = state.pendingApprovalCommand != null;
    final showQuestion = !showApproval && state.activeQuestion != null;
    final showCordis = !showApproval && !showQuestion && state.activeCordisRequest != null;
    final hasTakeover = showApproval || showQuestion || showCordis;
    final questionKey = state.questionRequest ?? state.activeQuestion?.interactionId;
    final activeTakeoverKey = showApproval
        ? 'a:${state.pendingApprovalInteractionId ?? state.pendingApprovalCommand.hashCode}'
        : (showQuestion
            ? (state.editorScope, questionKey)
            : (showCordis ? 'c:${state.activeCordisRequest!.interactionId}' : null));
    if (activeTakeoverKey != _lastTakeoverKey) {
      _lastTakeoverKey = activeTakeoverKey;
      // The assistant has continued. Offer a reply without stealing focus.
      _takeoverCollapsed = state.questionRequest is DeferredQuestion && _pendingSlideDir == 0;
    }
    if (_questionScope != state.editorScope || state.activePendingInteractionCount == 0) {
      _questionScope = state.editorScope;
      _questionDrafts.clear();
    } else if (_questionDrafts.isNotEmpty) {
      _questionDrafts.removeWhere((key, _) =>
          key is PendingInteraction && !state.pendingRequests.contains(key));
    }
    bool currentQuestion() {
      if (!mounted || state.activeQuestion == null) return false;
      final live = ref.read(appProvider);
      return state.editorScope == _editorScope(live) &&
          live.activeQuestion?.interactionId == state.activeQuestion!.interactionId &&
          (state.questionRequest == null || live.pendingInteractions.contains(state.questionRequest));
    }
    final showExpandedTakeover = hasTakeover && !_takeoverCollapsed;
    final streamOrStopNow = state.isStreaming || state.isStopping;
    if (_wasStreamOrStopActive && !streamOrStopNow) {
      _lastStreamEndedAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    _wasStreamOrStopActive = streamOrStopNow;
    final showRiskPill = perm.risky && !showExpandedTakeover && !state.isEmptyChat && !_plusOpen;
    final showReadOnlyPill =
        perm.id == 'read-only' && !showExpandedTakeover && !state.isEmptyChat && !_plusOpen;
    final showPlanPill = state.planMode && !showExpandedTakeover && !_plusOpen;
    final showTtsPill = state.isTtsSpeaking && !_plusOpen;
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
        (_plusOpen || _mentionTrigger != null || widget.focusNode.hasFocus)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (widget.focusNode.hasFocus) {
          widget.focusNode.unfocus();
        }
        if (_plusOpen) _setPlusOpen(false);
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
        (_mentionTrigger == '/' || _mentionTrigger == '@');
    if (!showSuggestions) {
      _latestCommands = const [];
      _latestRefs = const [];
      if (widget.suggestionsOpenNotifier?.value == true) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncSuggestionsNotifier(false);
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
          !showSuggestions;
      final size = inlineWithPills ? 36.0 : 42.0;
      final showActivityPill = state.isStreaming || hasNewBelow;
      final pillLabel = hasTakeover
          ? (showQuestion ? '等待回答' : '等待确认')
          : (state.isStreaming ? '正在回复' : '有新回复');
      final dropletButton = GrassBagGlassPillButton(
        tier: state.glassTier,
        // Always own its glass layer so `GrassBagMaterializeTransition` fades lower glass
        // shader `visibility` in 100% lock-step with upper icon/label even when inline!
        useOwnLayer: true,
        height: size,
        padding: EdgeInsets.symmetric(
          horizontal: showActivityPill ? 12.5 : (inlineWithPills ? 9.5 : 12.5),
        ),
        onTap: () => widget.onScrollToBottom?.call(),
        child: GrassBagMotion.resize(
          context,
          duration: const Duration(milliseconds: 220),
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
                  child: GlassBackdropGroup(
                    enabled: false,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.onJumpPreviousTurn != null && state.hasTurns) ...[
                          () {
                            final dropletSize = inlineWithPills ? 34.0 : 42.0;
                            final prevBtn = GrassBagGlassCircleButton(
                              key: const ValueKey('scroll-prev-turn-droplet'),
                              icon: CupertinoIcons.chevron_up,
                              iconSize: inlineWithPills ? 15.5 : 17.5,
                              size: dropletSize,
                              useOwnLayer: !inlineWithPills,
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
                                menuWidth: 216.0,
                                preferAbove: true,
                                items: [
                                  GrassBagContextMenuItem(
                                    label: '提问大纲',
                                    icon: CupertinoIcons.list_number,
                                    onTap: widget.onOpenTurnOutline!,
                                  ),
                                  GrassBagContextMenuItem(
                                    label: '收起全部思考与过程',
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
                                iconSize: inlineWithPills ? 15.5 : 17.5,
                                size: dropletSize,
                                useOwnLayer: !inlineWithPills,
                                tier: state.glassTier,
                                onTap: () {},
                              ),
                              child: prevBtn,
                            );
                          }(),
                          SizedBox(width: inlineWithPills ? 6 : 8),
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

    return LayoutBuilder(
      builder: (context, outerBox) {
        final availW = outerBox.maxWidth.isFinite
            ? outerBox.maxWidth
            : MediaQuery.sizeOf(context).width;
        final composerMaxW = GbViewportMetrics.readableColumnWidth(availW, wide: false);
        return Center(
          heightFactor: 1.0,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: composerMaxW),
            child: LayoutBuilder(
          builder: (context, dockBox) {
            final maxDockH = dockBox.maxHeight.isFinite ? dockBox.maxHeight : 560.0;
            final hasComposerAccessories = state.pendingAttachments.isNotEmpty ||
                _pickedReferences.isNotEmpty ||
                _activeQuote != null ||
                widget.editingContextNotifier?.value != null;
            final isTightDock = dockBox.maxHeight.isFinite &&
                (maxDockH < 290.0 || (maxDockH < 430.0 && hasComposerAccessories));
            final overlayOpen = showSuggestions || _plusOpen;
            final effectiveTextMaxLines = (overlayOpen && maxDockH < 260.0)
                ? 1
                : (maxDockH < 210.0
                    ? 2
                    : (maxDockH < 270.0 || (hasComposerAccessories && maxDockH < 420.0)
                        ? 3
                        : (isDesktopPlatform && maxDockH >= 480.0 ? 10 : 6)));
            final composerPlaceholder = state.isStopping
                ? '正在停止当前生成…'
                : (isHostNeedsAuth
                    ? '请点击下方「待授权」完成授权…'
                    : (needsModelConfig
                        ? '登录 DeepSeek 或添加 API Key 后即可对话…'
                        : (_activeQuote != null
                            ? '输入你对引用内容的提问…'
                            : (state.pendingAttachments.isNotEmpty
                                ? (state.isTemporaryChat
                                    ? (state.cleanupSupported
                                        ? '附件会在主机暂存，退出时请求清理'
                                        : '请更新连接桥，或移除附件发送文字')
                                    : '添加说明，或直接发送附件…')
                                : ((hasTakeover && _takeoverCollapsed)
                                    ? (showQuestion ? '展开上方问题即可回答' : '当前有待确认操作，点击上方横条展开处理')
                                    : (state.isStreaming
                                        ? '继续输入补充内容…'
                                        : (state.planMode
                                            ? '计划模式：先出方案，确认后执行…'
                                            : (state.isTemporaryChat
                                                ? (isDesktopPlatform
                                                    ? (state.enterToSend
                                                        ? '发送临时消息（Enter 发送）'
                                                        : '发送临时消息（⌘/Ctrl+Enter 发送）')
                                                    : '发送临时消息…')
                                                : (isDesktopPlatform
                                                    ? (state.enterToSend
                                                        ? '给 GrassBag 发消息…（Enter 发送 · Shift+Enter 换行）'
                                                        : '给 GrassBag 发消息…（⌘/Ctrl+Enter 发送 · Enter 换行）')
                                                    : (state.enterToSend
                                                        ? '给 GrassBag 发消息…（回车发送）'
                                                        : '给 GrassBag 发消息…'))))))))));
            final suggestionListMaxH = math.min(
              236.0,
              math.max(128.0, maxDockH - (hasStatusPills ? 192.0 : 152.0)),
            );
            // On compact phones with IME open (< 300dp dock height), fold "收起查看对话" inside
            // the takeover header so the card gains +44dp for options & input instead of crushing!
            final compactTakeover = showExpandedTakeover && maxDockH < 300.0;
            final compactActions = MediaQuery.textScalerOf(context).scale(12) * 12 + 162 >
                MediaQuery.sizeOf(context).width;
            final collapseBarH = !showExpandedTakeover || compactTakeover
                ? 0.0 : (compactActions ? 56.0 : 44.0);
            final takeoverMaxH = math.min(
              560.0,
              math.max(140.0, maxDockH - (hasStatusPills ? 48.0 : 0.0) - collapseBarH),
            );
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // The measured dock (including an expanded question) takes
                // priority. Navigation and popovers share only what remains.
                Flexible(
                  fit: FlexFit.loose,
                  child: _ComposerAccessorySpace(
                    navigation: !hasStatusPills && maxDockH >= 140.0 ? scrollDropletWidget() : null,
                    child: _ComposerOverlaySwitcher(
                    tier: state.glassTier,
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
                        // Watch ONLY `turns.length` rather than raw `s.turns` so 60/120Hz token deltas
                        // never rebuild the `@` suggestion overlay on every streamed character!
                        final leafTurnsCount = _mentionTrigger == '@'
                            ? leafRef.watch(appProvider.select((s) => s.turns.length))
                            : 0;
                        final leafTurns = (_mentionTrigger == '@' && leafTurnsCount > 0)
                            ? leafRef.read(appProvider).turns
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
                                          final hit = _toolFilePathExtractRe
                                              .firstMatch('${step.title} ${step.summary}');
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
                                      if (isSess &&
                                          (state.isTemporaryChat || p == 'session:$leafActiveSessionId')) {
                                        continue;
                                      }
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
                                    final cachedPaths = state.isTemporaryChat
                                        ? const <String>[]
                                        : ctrl.getCachedMentionFilePaths();
                                    for (final p in cachedPaths) {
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
                                    // 3b. 0ms workspace directories (`kind: 'folder'`)
                                    for (final dirPath in _getWorkspaceFolderPaths(
                                      leafWorkspaceFiles,
                                      cachedPaths,
                                    )) {
                                      final rank = rankFor(dirPath, '');
                                      if (rank >= 0 && seen.add(dirPath)) {
                                        candidates.add((
                                          item: {
                                            'path': dirPath,
                                            'kind': 'folder',
                                            'section': 'folder',
                                          },
                                          rank: rank,
                                          sectionOrder: 2,
                                        ));
                                      }
                                    }
                                    // 4. 0ms local recent sessions (omitted in Temporary Chat for strict isolation)
                                    var localSessAdded = 0;
                                    final cleanMentionQ =
                                        ChatComposerDock.splitMentionQueryAndLineAnchor(
                                          _mentionQuery,
                                        ).query;
                                    if (!state.isTemporaryChat) {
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
                                            sectionOrder: 3,
                                          ));
                                          if (++localSessAdded >= 6 && cleanMentionQ.isEmpty) break;
                                        }
                                      }
                                    }
                                    if (_mentionCategory != 'all') {
                                      candidates.retainWhere((c) {
                                        final sec = c.item['section'] ?? 'file';
                                        final kind = c.item['kind'] ?? 'file';
                                        return switch (_mentionCategory) {
                                          'recent' => sec == 'modified' || sec == 'recent',
                                          'file' => kind == 'file',
                                          'folder' => kind == 'folder',
                                          'session' => kind == 'session',
                                          _ => true,
                                        };
                                      });
                                    }
                                    if (cleanMentionQ.isNotEmpty) {
                                      candidates.sort((a, b) {
                                        final byRank = a.rank.compareTo(b.rank);
                                        if (byRank != 0) return byRank;
                                        final bySec = a.sectionOrder.compareTo(b.sectionOrder);
                                        if (bySec != 0) return bySec;
                                        final ap = a.item['path'] ?? '';
                                        final bp = b.item['path'] ?? '';
                                        final aNoSlash = ap.endsWith('/') && ap.length > 1
                                            ? ap.substring(0, ap.length - 1)
                                            : ap;
                                        final bNoSlash = bp.endsWith('/') && bp.length > 1
                                            ? bp.substring(0, bp.length - 1)
                                            : bp;
                                        final aBase = aNoSlash.substring(aNoSlash.lastIndexOf('/') + 1);
                                        final bBase = bNoSlash.substring(bNoSlash.lastIndexOf('/') + 1);
                                        final byBaseLen = aBase.length.compareTo(bBase.length);
                                        if (byBaseLen != 0) return byBaseLen;
                                        return ap.length.compareTo(bp.length);
                                      });
                                    } else {
                                      candidates.sort(
                                        (a, b) => a.sectionOrder.compareTo(b.sectionOrder),
                                      );
                                      if (_mentionCategory == 'all') {
                                        // Balanced initial quotas so 28 flat files NEVER starve
                                        // Folders & Past Sessions in the default `全部` tab!
                                        const quotas = <int, int>{0: 6, 1: 13, 2: 5, 3: 5};
                                        final counts = <int, int>{};
                                        final balanced = <Map<String, String>>[];
                                        final overflow = <Map<String, String>>[];
                                        for (final c in candidates) {
                                          final cur = counts[c.sectionOrder] ?? 0;
                                          final cap = quotas[c.sectionOrder] ?? 6;
                                          if (cur < cap) {
                                            counts[c.sectionOrder] = cur + 1;
                                            balanced.add(c.item);
                                          } else {
                                            overflow.add(c.item);
                                          }
                                        }
                                        for (var i = 0;
                                            i < overflow.length && balanced.length < 28;
                                            i++) {
                                          balanced.add(overflow[i]);
                                        }
                                        return balanced;
                                      }
                                    }
                                    return [
                                      for (var i = 0; i < candidates.length && i < 28; i++)
                                        candidates[i].item,
                                    ];
                                  }()
                                : const <Map<String, String>>[];
                            _latestCommands = filteredCommands;
                            _latestRefs = filteredRefs;
                            final referencedPaths = _mentionTrigger == '@'
                                ? _currentlyReferencedCleanPaths()
                                : const <String>{};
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
                                                    : '引用上下文${filteredRefs.isNotEmpty ? ' (${filteredRefs.length})' : ''} · 点 + 可多选',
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
                                            if (_mentionTrigger == '@' && _multiPickedInSession > 0)
                                              GrassBagSpringTap(
                                                key: const ValueKey('mention-done-btn'),
                                                onTap: () => _dismissSuggestions(
                                                  stripEmptyMentionTrigger: true,
                                                ),
                                                pressedScale: 0.92,
                                                enablePointerGlow: false,
                                                haptic: true,
                                                child: GrassBagFresnelGlassSurface(
                                                  isPill: true,
                                                  innerWell: true,
                                                  tintColor: t.primary.withValues(alpha: 0.90),
                                                  padding: const EdgeInsets.symmetric(
                                                    horizontal: 10,
                                                    vertical: 5,
                                                  ),
                                                  child: Text(
                                                    '完成 ($_multiPickedInSession)',
                                                    style: TextStyle(
                                                      fontSize: 11.5,
                                                      fontWeight: FontWeight.w700,
                                                      fontFeatures: const [
                                                        FontFeature.tabularFigures(),
                                                      ],
                                                      color: t.onPrimary,
                                                    ),
                                                  ),
                                                ),
                                              )
                                            else
                                              Tooltip(
                                                message: '关闭提示',
                                                excludeFromSemantics: true,
                                                child: Semantics(
                                                  button: true,
                                                  label: '关闭提示',
                                                  child: GrassBagSpringTap(
                                                    onTap: () => _dismissSuggestions(
                                                      stripEmptyMentionTrigger:
                                                          _mentionTrigger == '@' &&
                                                          _mentionQuery.trim().isEmpty,
                                                    ),
                                                    pressedScale: 0.88,
                                                    haptic: true,
                                                    child: SizedBox(
                                                      width: 36,
                                                      height: 36,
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
                                      if (_mentionTrigger == '@')
                                        Padding(
                                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                                          child: SingleChildScrollView(
                                            scrollDirection: Axis.horizontal,
                                            physics: const BouncingScrollPhysics(),
                                            child: Row(
                                              children: [
                                                for (final cat in [
                                                  ('all', '全部', CupertinoIcons.square_grid_2x2),
                                                  ('recent', '改动/近期', CupertinoIcons.sparkles),
                                                  ('file', '文件', CupertinoIcons.doc_text),
                                                  ('folder', '目录', CupertinoIcons.folder),
                                                  if (!state.isTemporaryChat)
                                                    ('session', '会话', CupertinoIcons.chat_bubble_text),
                                                ])
                                                  Padding(
                                                    padding: const EdgeInsets.only(right: 6),
                                                    child: GrassBagSpringTap(
                                                      key: ValueKey('mention-cat-${cat.$1}'),
                                                      pressedScale: 0.93,
                                                      enablePointerGlow: false,
                                                      haptic: true,
                                                      onTap: () {
                                                        if (_mentionCategory != cat.$1) {
                                                          _mentionCategory = cat.$1;
                                                          _activeSuggestionIdxNotifier.value = 0;
                                                          _suggestionTickNotifier.value++;
                                                        }
                                                      },
                                                      child: Container(
                                                        padding: const EdgeInsets.symmetric(
                                                          horizontal: 9,
                                                          vertical: 4.5,
                                                        ),
                                                        decoration: ShapeDecoration(
                                                          color: _mentionCategory == cat.$1
                                                              ? t.primary.withValues(
                                                                  alpha: t.isDark ? 0.24 : 0.14,
                                                                )
                                                              : t.fill1,
                                                          shape: RoundedSuperellipseBorder(
                                                            borderRadius: BorderRadius.circular(10),
                                                            side: BorderSide(
                                                              color: _mentionCategory == cat.$1
                                                                  ? t.primary.withValues(
                                                                      alpha: t.isDark ? 0.38 : 0.26,
                                                                    )
                                                                  : Colors.transparent,
                                                              width: 0.65,
                                                            ),
                                                          ),
                                                        ),
                                                        child: Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            Icon(
                                                              cat.$3,
                                                              size: 11,
                                                              color: _mentionCategory == cat.$1
                                                                  ? t.primary
                                                                  : t.text3,
                                                            ),
                                                            const SizedBox(width: 4),
                                                            Text(
                                                              cat.$2,
                                                              style: TextStyle(
                                                                fontSize: 11.2,
                                                                fontWeight: _mentionCategory == cat.$1
                                                                    ? FontWeight.w700
                                                                    : FontWeight.w500,
                                                                color: _mentionCategory == cat.$1
                                                                    ? t.primary
                                                                    : t.text2,
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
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
                                                              borderRadius: 13,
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
                                                                        : [
                                                                            t.primary.withValues(alpha: 0.0),
                                                                            t.primary.withValues(alpha: 0.0),
                                                                          ],
                                                                  ),
                                                                  shape: RoundedSuperellipseBorder(
                                                                    borderRadius: BorderRadius.circular(13),
                                                                    side: BorderSide(
                                                                      color: active
                                                                          ? t.primary.withValues(
                                                                              alpha: t.isDark ? 0.34 : 0.24)
                                                                          : t.primary.withValues(alpha: 0.0),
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
                                                                        maxLines: cmd.command == '/temp' ? null : 1,
                                                                        overflow: cmd.command == '/temp'
                                                                            ? TextOverflow.clip
                                                                            : TextOverflow.ellipsis,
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
                                                                      ? '当前未连接到主机，连接后可用 @ 引用文件'
                                                                      : (state.isTemporaryChat
                                                                          ? '临时聊天仅支持引用当前临时沙箱内的文件'
                                                                          : (state.activeWorkspace.isEmpty
                                                                              ? '暂未选择工作区，选择后可用 @ 引用文件'
                                                                              : '未找到匹配文件，可继续输入路径关键词')),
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
                                                              ] else if (!state.isTemporaryChat &&
                                                                  state.activeWorkspace.isEmpty) ...[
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
                                                            'folder' => '工作区目录',
                                                            'session' => '历史对话',
                                                            _ => '工作区文件',
                                                          };
                                                          final active = (isDesktopPlatform || _keyboardNavigatingSuggestions) &&
                                                              ri ==
                                                                  activeSuggestionIdx.clamp(
                                                                    0,
                                                                    filteredRefs.length - 1,
                                                                  );
                                                          final kind = refItem['kind'] ?? 'file';
                                                          final isSess = kind == 'session';
                                                          final isFolder = kind == 'folder';
                                                          final rawPath = refItem['path'] ?? '';
                                                          final rawLabel = refItem['label'] ?? '';
                                                          final diffBadge = refItem['diffBadge'] ?? '';
                                                          final cleanNoTrail = isFolder &&
                                                                  rawPath.endsWith('/') &&
                                                                  rawPath.length > 1
                                                              ? rawPath.substring(0, rawPath.length - 1)
                                                              : rawPath;
                                                          final lastSlash = cleanNoTrail.lastIndexOf('/');
                                                          final primaryText = isSess
                                                              ? (rawLabel.isNotEmpty ? rawLabel : rawPath)
                                                              : (isFolder
                                                                  ? '${lastSlash >= 0 ? cleanNoTrail.substring(lastSlash + 1) : cleanNoTrail}/'
                                                                  : (lastSlash >= 0
                                                                      ? rawPath.substring(lastSlash + 1)
                                                                      : rawPath));
                                                          final secondaryText = isSess
                                                              ? (rawLabel.isNotEmpty ? rawPath : '')
                                                              : (lastSlash > 0
                                                                  ? cleanNoTrail.substring(0, lastSlash)
                                                                  : '');
                                                          final isAlreadyReferenced =
                                                              referencedPaths.contains(rawPath);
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
                                                                      color: isSess
                                                                          ? t.dusk
                                                                          : (isFolder ? t.ok : t.primary),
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
                                                                      : [
                                                                          t.primary.withValues(alpha: 0.0),
                                                                          t.primary.withValues(alpha: 0.0),
                                                                        ],
                                                                ),
                                                                shape: RoundedSuperellipseBorder(
                                                                  borderRadius: BorderRadius.circular(13),
                                                                  side: BorderSide(
                                                                    color: active
                                                                        ? t.primary.withValues(
                                                                            alpha: t.isDark ? 0.34 : 0.24)
                                                                        : t.primary.withValues(alpha: 0.0),
                                                                    width: 0.65,
                                                                  ),
                                                                ),
                                                              ),
                                                              padding: const EdgeInsets.only(
                                                                left: 8,
                                                                right: 4,
                                                                top: 4,
                                                                bottom: 4,
                                                              ),
                                                              child: Row(
                                                                children: [
                                                                  Expanded(
                                                                    child: GrassBagSpringTap(
                                                                      borderRadius: 10,
                                                                      enablePointerGlow: false,
                                                                      onTap: () => _applySuggestion(
                                                                        rawPath,
                                                                        refItem: refItem,
                                                                      ),
                                                                      child: Padding(
                                                                        padding: const EdgeInsets.symmetric(
                                                                          vertical: 2.5,
                                                                        ),
                                                                        child: Row(
                                                                          children: [
                                                                            Icon(
                                                                              isSess
                                                                                  ? CupertinoIcons.chat_bubble_text_fill
                                                                                  : (isFolder
                                                                                      ? CupertinoIcons.folder_fill
                                                                                      : previewFileIcon(rawPath)),
                                                                              size: 14.5,
                                                                              color: isSess
                                                                                  ? t.dusk
                                                                                  : (isFolder
                                                                                      ? t.ok
                                                                                      : (diffBadge.isNotEmpty
                                                                                          ? t.warn
                                                                                          : t.primary)),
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
                                                                          ],
                                                                        ),
                                                                      ),
                                                                    ),
                                                                  ),
                                                                  if (diffBadge.isNotEmpty) ...[
                                                                    const SizedBox(width: 5),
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
                                                                  if (isFolder && rawPath.isNotEmpty) ...[
                                                                    const SizedBox(width: 2),
                                                                    Tooltip(
                                                                      message: '进入此目录浏览文件',
                                                                      child: GrassBagSpringTap(
                                                                        key: ValueKey('mention-browse-$rawPath'),
                                                                        pressedScale: 0.88,
                                                                        enablePointerGlow: false,
                                                                        haptic: true,
                                                                        minHitWidth: 38,
                                                                        minHitHeight: 38,
                                                                        onTap: () => _drillIntoMentionFolder(rawPath),
                                                                        child: Container(
                                                                          padding: const EdgeInsets.symmetric(
                                                                            horizontal: 6.5,
                                                                            vertical: 3,
                                                                          ),
                                                                          decoration: ShapeDecoration(
                                                                            color: t.fill1,
                                                                            shape: const StadiumBorder(),
                                                                          ),
                                                                          child: Row(
                                                                            mainAxisSize: MainAxisSize.min,
                                                                            children: [
                                                                              Text(
                                                                                '进入',
                                                                                style: TextStyle(
                                                                                  fontSize: 10.2,
                                                                                  fontWeight: FontWeight.w600,
                                                                                  color: t.primary,
                                                                                ),
                                                                              ),
                                                                              const SizedBox(width: 2),
                                                                              Icon(
                                                                                CupertinoIcons.chevron_right,
                                                                                size: 10,
                                                                                color: t.primary,
                                                                              ),
                                                                            ],
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ),
                                                                  ],
                                                                  if (!isSess && !isFolder && rawPath.isNotEmpty) ...[
                                                                    const SizedBox(width: 2),
                                                                    Tooltip(
                                                                      message: '预览并点选行号区间',
                                                                      child: GrassBagSpringTap(
                                                                        key: ValueKey('mention-preview-$rawPath'),
                                                                        pressedScale: 0.88,
                                                                        enablePointerGlow: false,
                                                                        haptic: true,
                                                                        onTap: () {
                                                                          showWorkspaceFilePreviewSheet(
                                                                            context,
                                                                            path: rawPath,
                                                                            title: primaryText,
                                                                            popOnApplyReference: true,
                                                                            onApplyReference: (pickedRef) {
                                                                              _applySuggestion(
                                                                                pickedRef,
                                                                                refItem: {
                                                                                  ...refItem,
                                                                                  'path': pickedRef,
                                                                                },
                                                                              );
                                                                            },
                                                                          );
                                                                        },
                                                                        child: SizedBox(
                                                                          width: 30,
                                                                          height: 30,
                                                                          child: Center(
                                                                            child: Icon(
                                                                              CupertinoIcons.doc_text_search,
                                                                              size: 13.5,
                                                                              color: t.text3,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ),
                                                                  ],
                                                                  const SizedBox(width: 2),
                                                                  Tooltip(
                                                                    message: isAlreadyReferenced
                                                                        ? '取消引用'
                                                                        : '加入多选（保持面板开启）',
                                                                    child: GrassBagSpringTap(
                                                                      key: ValueKey('mention-multipick-$rawPath'),
                                                                      pressedScale: 0.88,
                                                                      enablePointerGlow: false,
                                                                      haptic: true,
                                                                      onTap: () => _toggleMultiPickReference(refItem),
                                                                      child: SizedBox(
                                                                        width: 32,
                                                                        height: 32,
                                                                        child: Center(
                                                                          child: Container(
                                                                            width: 22,
                                                                            height: 22,
                                                                            decoration: ShapeDecoration(
                                                                              color: isAlreadyReferenced
                                                                                  ? t.primary
                                                                                  : t.fill1,
                                                                              shape: CircleBorder(
                                                                                side: BorderSide(
                                                                                  color: isAlreadyReferenced
                                                                                      ? t.primary
                                                                                      : t.sep,
                                                                                  width: 0.7,
                                                                                ),
                                                                              ),
                                                                            ),
                                                                            child: Icon(
                                                                              isAlreadyReferenced
                                                                                  ? CupertinoIcons.checkmark
                                                                                  : CupertinoIcons.plus,
                                                                              size: 11.5,
                                                                              color: isAlreadyReferenced
                                                                                  ? t.onPrimary
                                                                                  : t.text2,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ],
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
                                maxHeight: _useAndroidPlusDeck
                                    ? math.min(270.0, math.max(0.0, maxDockH -
                                        math.max(108.0, widget.composerHeightNotifier?.value ?? 108.0) - 14.0))
                                    : GrassBagAppleNativeUi.isIosOrIpad && !state.isTemporaryChat
                                        ? math.max(0.0, maxDockH -
                                            math.max(108.0, widget.composerHeightNotifier?.value ?? 108.0) - 14.0)
                                        : double.infinity,
                              ),
                              child: GlassBackdropGroup(
                                enabled: false,
                                child: GrassBagGlass(
                                  tier: state.glassTier,
                                  borderRadius: 30,
                                  elevated: true,
                                  androidInkRevealGate: _useAndroidPlusDeck
                                      ? const Interval(0.22, 0.86,
                                          curve: Curves.easeInOut)
                                      : null,
                                  useSheetSettings: true,
                                  interactiveGlow: false,
                                  clipBehavior: Clip.antiAlias,
                                  child: _PlusDeckContent(
                                    onClose: () => _setPlusOpen(false),
                                    onCloseForRoute: () {
                                      _setPlusOpen(false);
                                      widget.focusNode.unfocus();
                                    },
                                    onOpenTerminal: widget.onOpenTerminal,
                                    onOpenExpandedEditor: _openExpandedComposerSheet,
                                    onOpenVoice: (state.speechConfigured ||
                                            GrassBagNativeBridge.instance.hasNativeChannel)
                                        ? _openVoiceInput
                                        : null,
                                    onTriggerMention: () => _triggerQuickInsertToken('@'),
                                    mentionMenu: _buildMentionLongPressMenu,
                                    onTriggerSlash: () => _triggerQuickInsertToken('/'),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(key: ValueKey('composer-overlay-empty')),
                    ),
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
                      // An outgoing wide toolbar cannot safely lay out under a
                      // newly visible IME or an accessibility scale change.
                      key: ValueKey((compactActions, compactTakeover)),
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
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  GrassBagGlassPillButton(
                                    key: const ValueKey('takeover-stop-recall-btn'),
                                    tier: state.glassTier,
                                    height: compactActions ? 48 : 34,
                                    padding: const EdgeInsets.symmetric(horizontal: 11),
                                    onTap: () {
                                      _flushDraftSync();
                                      final latestTurn = ref
                                          .read(appProvider)
                                          .turns
                                          .where((tr) => tr.userMessage != null)
                                          .lastOrNull;
                                      if (latestTurn != null) {
                                        unawaited(ctrl.recallTurn(latestTurn));
                                      } else {
                                        ctrl.cancelStreaming();
                                      }
                                    },
                                    child: compactActions
                                        ? Tooltip(
                                            message: '撤回本轮',
                                            child: Icon(CupertinoIcons.arrow_uturn_left, color: t.primary, size: 22),
                                          )
                                        : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          CupertinoIcons.arrow_uturn_left,
                                          size: 12,
                                          color: t.primary,
                                        ),
                                        const SizedBox(width: 4.5),
                                        Text(
                                          '撤回本轮',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: t.primary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  GrassBagGlassPillButton(
                                    key: const ValueKey('takeover-stop-btn'),
                                    tier: state.glassTier,
                                    height: compactActions ? 48 : 34,
                                    padding: const EdgeInsets.symmetric(horizontal: 11),
                                    onTap: () {
                                      _flushDraftSync();
                                      ctrl.cancelStreaming();
                                    },
                                    child: compactActions
                                        ? Tooltip(
                                            message: '停止',
                                            child: Icon(CupertinoIcons.stop_fill, color: t.err, size: 22),
                                          )
                                        : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(CupertinoIcons.stop_fill, size: 11, color: t.err),
                                        const SizedBox(width: 4.5),
                                        Text(
                                          '停止',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: t.err,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  GrassBagGlassPillButton(
                                    tier: state.glassTier,
                                    height: compactActions ? 48 : 34,
                                    padding: const EdgeInsets.symmetric(horizontal: 12),
                                    onTap: () => setState(() {
                                      _pendingSlideDir = 0;
                                      _takeoverCollapsed = true;
                                    }),
                                    child: compactActions
                                        ? Tooltip(
                                            message: '收起查看对话',
                                            child: Icon(CupertinoIcons.chevron_down, color: t.text2, size: 22),
                                          )
                                        : Row(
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
                                ],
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
                                            state.questionRequest is DeferredQuestion
                                                ? '还有问题可补答 · 点击展开'
                                                : compactActions ? '展开待办' : showApproval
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
                                          if (showCompactNudgePill || state.isCompactingContext)
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: EdgeInsets.only(
                                                left: 11,
                                                right: state.isCompactingContext ? 11 : 4,
                                              ),
                                              onTap: () {
                                                if (!state.isCompactingContext) {
                                                  if (_plusOpen) _setPlusOpen(false);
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
                                                  if (!state.isCompactingContext) ...[
                                                    const SizedBox(width: 6),
                                                    Container(width: 0.6, height: 14, color: t.sep),
                                                    Tooltip(
                                                      message: '忽略精简提醒',
                                                      child: GestureDetector(
                                                        behavior: HitTestBehavior.opaque,
                                                        onTap: () {
                                                          GrassBagHaptics.selection();
                                                          setState(() => _compactNudgeDismissed = true);
                                                        },
                                                        child: SizedBox(
                                                          width: 28,
                                                          height: 32,
                                                          child: Icon(
                                                            CupertinoIcons.xmark,
                                                            size: 11.5,
                                                            color: t.text2,
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                            ),
                                          if (showPlanPill)
                                            GrassBagGlassPillButton(
                                              tier: state.glassTier,
                                              height: 34,
                                              useOwnLayer: false,
                                              padding: const EdgeInsets.only(left: 11, right: 4),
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
                                                  const SizedBox(width: 6),
                                                  Container(width: 0.6, height: 14, color: t.sep),
                                                  Tooltip(
                                                    message: '退出计划模式',
                                                    child: GestureDetector(
                                                      behavior: HitTestBehavior.opaque,
                                                      onTap: () {
                                                        GrassBagHaptics.selection();
                                                        unawaited(ctrl.setPlanMode(false));
                                                      },
                                                      child: SizedBox(
                                                        width: 28,
                                                        height: 32,
                                                        child: Icon(
                                                          CupertinoIcons.xmark,
                                                          size: 11.5,
                                                          color: t.dusk,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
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

                  // One queue preview, independent of the pending-send inbox.
                  GrassBagSmoothDisclosure(
                    expanded: !showExpandedTakeover &&
                        !_plusOpen &&
                        (state.queuedMessages.isNotEmpty ||
                            state.lastRemovedQueuedMessage != null),
                    fade: false,
                    useMaterialize: true,
                    materializeTier: state.glassTier,
                    child: ComposerQueueDeck(
                      queuedMessages: state.queuedMessages,
                      lastRemovedItem: state.lastRemovedQueuedMessage,
                      isStreaming: state.isStreaming,
                      tier: state.glassTier,
                      onBeforeRecall: _flushDraftSync,
                    ),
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
                      workspaceName: state.isTemporaryChat ? '临时沙箱' : state.activeWorkspace,
                      request: state.approval,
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
                      onDecision: (decision) {
                        final live = ref.read(appProvider);
                        if (live.pendingApprovalInteractionId != state.pendingApprovalInteractionId ||
                            !live.pendingInteractions.contains(state.approval)) {
                          return Future.value(false);
                        }
                        return ctrl.resolveApproval(decision);
                      },
                      onApprovePrefix: !state.isDshConnected ||
                              sessionApprovalTool(state.approval) == null
                          ? null
                          : (prefix) async {
                              final request = state.approval!;
                              if (!await confirmSessionApproval(context, request,
                                  target: state.pendingApprovalCommand!, inChat: true, prefix: prefix)) {
                                return false;
                              }
                              if (!mounted || !ref.read(appProvider).pendingInteractions.contains(request)) {
                                return false;
                              }
                              return ctrl.approveWithCommandPrefix(prefix);
                            },
                      onDenyWithFeedback: !state.isDshConnected ? null : (feedback) {
                        final live = ref.read(appProvider);
                        if (live.pendingApprovalInteractionId != state.pendingApprovalInteractionId ||
                            !live.pendingInteractions.contains(state.approval)) {
                          return Future.value(false);
                        }
                        return ctrl.denyApprovalWithFeedback(feedback);
                      },
                    )
                  : (showQuestion && !_takeoverCollapsed)
                      ? _UserQuestionTakeoverCard(
                          key: ValueKey((state.editorScope, questionKey)),
                          question: state.activeQuestion!,
                          deferred: state.questionRequest is DeferredQuestion,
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
                          initialDraft: _questionDrafts[questionKey],
                          onDraftChanged: (draft) {
                            if (currentQuestion()) _questionDrafts[questionKey!] = draft;
                          },
                          maxHeight: takeoverMaxH,
                          tier: state.glassTier,
                          onSubmit: (payload) async {
                            if (!currentQuestion()) return false;
                            final ok = await ctrl.resolveUserQuestion(payload, expected: state.questionRequest);
                            if (ok) _questionDrafts.remove(questionKey);
                            return ok;
                          },
                          onCancel: () async {
                            if (!currentQuestion()) return false;
                            if (state.questionRequest is DeferredQuestion) {
                              setState(() => _takeoverCollapsed = true);
                              return false;
                            }
                            final ok = await ctrl.skipUserQuestion(expected: state.questionRequest);
                            if (ok) _questionDrafts.remove(questionKey);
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
                                  final sel = widget.controller.selection;
                                  final hasRangeSelection = sel.isValid && !sel.isCollapsed;
                                  final atInputTop = !hasRangeSelection &&
                                      (!_inputScrollCtrl.hasClients || _inputScrollCtrl.offset <= 2.0);
                                  if (d.delta.dy > 0 && atInputTop) {
                                    _composerSwipeDownAccum += d.delta.dy;
                                    _composerDragY.value =
                                        10.0 * (1.0 - math.exp(-_composerSwipeDownAccum / 56.0));
                                  } else {
                                    _composerSwipeDownAccum = 0.0;
                                    if (_composerDragY.value != 0.0) _composerDragY.value = 0.0;
                                  }
                                },
                                onVerticalDragEnd: (d) {
                                  final vel = d.primaryVelocity ?? 0.0;
                                  final sel = widget.controller.selection;
                                  final hasRangeSelection = sel.isValid && !sel.isCollapsed;
                                  final atInputTop = !hasRangeSelection &&
                                      (!_inputScrollCtrl.hasClients || _inputScrollCtrl.offset <= 2.0);
                                  if (atInputTop &&
                                      (_composerSwipeDownAccum > 68.0 ||
                                          (_composerSwipeDownAccum > 32.0 && vel > 880.0))) {
                                    if (_plusOpen) {
                                      _setPlusOpen(false);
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
                                  child: DecoratedBox(
                                    decoration: ShapeDecoration(
                                      shape: RoundedSuperellipseBorder(
                                        borderRadius: BorderRadius.circular(28),
                                      ),
                                      shadows: [
                                        BoxShadow(
                                          color: t.isDark
                                              ? t.primary.withValues(alpha: 0.09)
                                              : const Color(0x1314446E),
                                          blurRadius: 22,
                                          offset: const Offset(0, 6),
                                        ),
                                      ],
                                    ),
                                    child: CustomPaint(
                                      foregroundPainter: _ComposerOpticalRimPainter(
                                        isDark: t.isDark,
                                        borderRadius: 28,
                                        accent: t.primaryHi,
                                        prominentShell: true,
                                      ),
                                      child: GrassBagGlass(
                                        key: const ValueKey('composer-pill'),
                                        tier: state.glassTier,
                                        borderRadius: 28,
                                        elevated: true,
                                        // Keep live glass behind the editor's own ink.
                                        androidForegroundLegibility: widget.immersiveBackdrop,
                                        useCardQuality: false,
                                        interactiveGlow: false,
                                        tintColor: t.isDark
                                            ? Color.lerp(t.cardSolid, t.primary, 0.07)!
                                                .withValues(alpha: 0.62)
                                            : Colors.white.withValues(alpha: 0.72),
                                        padding: EdgeInsets.fromLTRB(10, 8, 10, 8 - inset),
                                        child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if ((widget.editingContextNotifier?.value == null
                                        ? ctrl.activeDraftScope : null) case final scope?)
                                      ComposerDraftWarning(
                                        status: ctrl.draftSaves,
                                        scope: scope,
                                        isClear: () => widget.controller.text.isEmpty,
                                        onRetry: () {
                                          if (!mounted || widget.editingContextNotifier?.value != null ||
                                              _editorScope(ref.read(appProvider)) != state.editorScope ||
                                              ctrl.activeDraftScope != scope) {
                                            return;
                                          }
                                          // Include edits made inside the typing debounce. Never
                                          // replace editor text, send, or dismiss the keyboard.
                                          _flushDraftSync();
                                          ctrl.retryComposerDraft(scope);
                                        },
                                      ),
                                    GrassBagSmoothDisclosure(
                                      expanded:
                                          state.offlineUnsentNotice != null &&
                                              (!state.isDshConnected || state.isTemporaryChat),
                                      duration: const Duration(milliseconds: 180),
                                      reverseDuration: const Duration(milliseconds: 140),
                                      child: state.offlineUnsentNotice == null
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              key: const ValueKey('composer-offline-unsent-strip'),
                                              padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                                      child: GrassBagFresnelGlassSurface(
                                        borderRadius: 16,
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
                                                maxLines: state.isTemporaryChat ? 4 : 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w500,
                                                  height: 1.3,
                                                  color: t.text,
                                                ),
                                              ),
                                            ),
                                            if (!state.isDshConnected) ...[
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
                                            ],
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
                                            padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                                            child: GrassBagFresnelGlassSurface(
                                              borderRadius: 16,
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
                                                  padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                                          child: GrassBagFresnelGlassSurface(
                                            borderRadius: 16,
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
                                                  child: GestureDetector(
                                                    behavior: HitTestBehavior.opaque,
                                                    onTap: widget.onJumpToTurn != null
                                                        ? () {
                                                            GrassBagHaptics.selection();
                                                            widget.onJumpToTurn!(editCtx.turnId);
                                                          }
                                                        : null,
                                                    child: Text(
                                                      '正在编辑：${GrassBagController.splitLeadingMarkdownQuote(editCtx.originalText).body.replaceAll('\n', ' ').trim()}',
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight: FontWeight.w500,
                                                        color: t.primary,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                if (!state.isStreaming && editCtx.canBranchOrRestart) ...[
                                                  const SizedBox(width: 6),
                                                  Tooltip(
                                                    message: _editBranchResend
                                                        ? '点击切换为在对话末尾重发'
                                                        : (editCtx.isFirstTurn
                                                            ? '点击切换为回退首条提问重发'
                                                            : '点击切换为从此处分叉重发'),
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
                                                                      ? CupertinoIcons.arrow_uturn_left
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
                                                                  ? (state.isTemporaryChat
                                                                      ? '原位重发'
                                                                      : (editCtx.isFirstTurn
                                                                          ? '新会话重发'
                                                                          : '分支重发'))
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
                                            padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                                      child: GrassBagFresnelGlassSurface(
                                        borderRadius: 16,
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
                                    final tc = _tokenController;
                                    final refsSnapshot = [
                                      for (final r in _pickedReferences)
                                        if (tc == null ||
                                            (_isDetachedReference(r) &&
                                                !tc.containsReferencePath(
                                                  (r['path'] ?? '').toString(),
                                                )))
                                          r,
                                    ];
                                      return GrassBagSmoothDisclosure(
                                        expanded: refsSnapshot.isNotEmpty,
                                        duration: const Duration(milliseconds: 180),
                                        reverseDuration: const Duration(milliseconds: 140),
                                        child: refsSnapshot.isEmpty
                                            ? const SizedBox.shrink()
                                            : SizedBox(
                                                height: 34,
                                                child: _ComposerAlphaFadeRail(
                                                  child: ListView.separated(
                                                    scrollDirection: Axis.horizontal,
                                                    physics: const BouncingScrollPhysics(),
                                                    padding: const EdgeInsets.fromLTRB(4, 2, 18, 4),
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
                                                      final chipAccent = isSess ? t.dusk : t.primary;
                                                      return GrassBagFresnelGlassSurface(
                                                        isPill: true,
                                                        innerWell: false,
                                                        elevated: false,
                                                        tintColor: chipAccent.withValues(
                                                          alpha: t.isDark ? 0.19 : 0.10,
                                                        ),
                                                        height: 28,
                                                        padding: const EdgeInsets.only(left: 8.5, right: 2),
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
                                                                    color: chipAccent,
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
                                                                        color: chipAccent,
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
                                                                width: 26,
                                                                height: 28,
                                                                child: Center(
                                                                  child: Icon(
                                                                    CupertinoIcons.xmark,
                                                                    size: 11.0,
                                                                    color: chipAccent,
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
                                              ),
                                      );
                                    }(),
                                    () {
                                      final attsSnapshot =
                                          List<ComposerAttachment>.of(state.pendingAttachments);
                                      final hasImageAtts = attsSnapshot.any(
                                        (a) =>
                                            classifyPreviewFile(a.name, mimeType: a.mimeType) ==
                                                PreviewFileKind.rasterImage &&
                                            a.bytes != null &&
                                            a.bytes!.isNotEmpty,
                                      );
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
                                                height: hasImageAtts ? 68 : 42,
                                                child: _ComposerAlphaFadeRail(
                                                  child: ListView.separated(
                                                    scrollDirection: Axis.horizontal,
                                                    clipBehavior: Clip.hardEdge,
                                                    physics: const BouncingScrollPhysics(),
                                                    padding: const EdgeInsets.fromLTRB(4, 4, 22, 4),
                                                    itemCount: attsSnapshot.length,
                                                    separatorBuilder: (_, __) => const SizedBox(width: 7.5),
                                                    itemBuilder: (_, idx) {
                                                      final att = attsSnapshot[idx];
                                                      final temporaryOwner = state.temporaryAttachmentOwner;
                                                      final fileKind = classifyPreviewFile(
                                                        att.name,
                                                        mimeType: att.mimeType,
                                                      );
                                                      final hasImgBytes = fileKind == PreviewFileKind.rasterImage &&
                                                          att.bytes != null &&
                                                          att.bytes!.isNotEmpty;
                                                      if (hasImgBytes) {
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
                                                                    temporaryOwner: temporaryOwner,
                                                                  ),
                                                                  child: SizedBox(
                                                                    width: 48,
                                                                    height: 48,
                                                                    child: DecoratedBox(
                                                                      position: DecorationPosition.foreground,
                                                                      decoration: ShapeDecoration(
                                                                        shape: RoundedSuperellipseBorder(
                                                                          borderRadius: BorderRadius.circular(13),
                                                                          side: BorderSide(
                                                                            color: t.primary.withValues(alpha: 0.30),
                                                                            width: 0.65,
                                                                          ),
                                                                        ),
                                                                      ),
                                                                      child: ClipRSuperellipse(
                                                                        borderRadius: BorderRadius.circular(13),
                                                                        child: temporaryOwner != null
                                                                            ? TemporaryAttachmentRaster(
                                                                                owner: temporaryOwner,
                                                                                bytes: att.bytes!,
                                                                                maxEdge: 144,
                                                                                fit: BoxFit.cover,
                                                                                fallback: Center(
                                                                                  child: Icon(CupertinoIcons.photo_fill,
                                                                                      size: 16, color: t.primary),
                                                                                ),
                                                                              )
                                                                            : Image.memory(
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
                                                                          child: Container(
                                                                            width: 20,
                                                                            height: 20,
                                                                            alignment: Alignment.center,
                                                                            decoration: ShapeDecoration(
                                                                              color: Colors.black.withValues(alpha: 0.58),
                                                                              shape: CircleBorder(
                                                                                side: BorderSide(
                                                                                  color: Colors.white.withValues(alpha: 0.36),
                                                                                  width: 0.6,
                                                                                ),
                                                                              ),
                                                                            ),
                                                                            child: const Icon(
                                                                              CupertinoIcons.xmark,
                                                                              size: 10.0,
                                                                              color: Colors.white,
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
                                                        child: _ComposerOpticalPill(
                                                          isPill: true,
                                                          height: 32,
                                                          accentTint: t.primary,
                                                          padding: const EdgeInsets.only(left: 10, right: 2),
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
                                                                          temporaryOwner: temporaryOwner,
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
                                                                          color: t.isDark ? t.primaryHi : t.primary,
                                                                        ),
                                                                      ),
                                                                    ),
                                                                    if (att.sizeBytes > 0) ...[
                                                                      const SizedBox(width: 4.5),
                                                                      Text(
                                                                        att.humanSize,
                                                                        style: TextStyle(
                                                                          fontSize: 10.8,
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
                                                              Tooltip(
                                                                message: '移除附件',
                                                                child: GestureDetector(
                                                                  behavior: HitTestBehavior.opaque,
                                                                  onTap: () {
                                                                    HapticFeedback.selectionClick();
                                                                    ctrl.removePendingAttachment(att.id);
                                                                  },
                                                                  child: SizedBox(
                                                                    width: 28,
                                                                    height: 32,
                                                                    child: Center(
                                                                      child: Icon(
                                                                        CupertinoIcons.xmark_circle_fill,
                                                                        size: 14.5,
                                                                        color: t.primary.withValues(alpha: 0.72),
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
                                  RepaintBoundary(
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.translucent,
                                      onTap: () {
                                        if (!widget.focusNode.hasFocus) {
                                          widget.focusNode.requestFocus();
                                        }
                                      },
                                      child: Padding(
                                        // Balanced compact rhythm so composer stays sleek with attachments or drafts.
                                        padding: EdgeInsets.fromLTRB(8, 2.5, 8, 8.5 - inset),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment: CrossAxisAlignment.stretch,
                                          children: [
                                            // Dock `展开编辑` & character counter at the TOP-RIGHT above the
                                            // TextField so tapping the end of the last line to position the
                                            // caret NEVER accidentally pops the fullscreen editor sheet!
                                            ValueListenableBuilder<TextEditingValue>(
                                              valueListenable: widget.controller,
                                              builder: (ctx, val, _) {
                                                final serializedLen = _serializedDraftText().length;
                                                final newlineCount = '\n'.allMatches(val.text).length;
                                                final showExpand = serializedLen >= 90 || newlineCount >= 2;
                                                final showCount = serializedLen >= 2000;
                                                final showWrapCode = _pastedCodeOfferRange != null &&
                                                    val.text.isNotEmpty &&
                                                    !val.text.contains('```');
                                                final slashMatch = _mentionTrigger == '/'
                                                    ? null
                                                    : RegExp(r'^\s*[/／]([a-zA-Z0-9_:.-]+)(?=\s|$)')
                                                        .firstMatch(val.text);
                                                final activeSlashCmd = slashMatch != null
                                                    ? '/${(slashMatch.group(1) ?? '').toLowerCase()}'
                                                    : null;
                                                final hasTopRow = showExpand ||
                                                    showCount ||
                                                    showWrapCode ||
                                                    activeSlashCmd != null;
                                                final warn = serializedLen >= 8000;
                                                final matchedSlashTitle = activeSlashCmd == null
                                                    ? null
                                                    : ref
                                                        .read(appProvider)
                                                        .slashCommands
                                                        .where(
                                                          (c) =>
                                                              c.command.toLowerCase() ==
                                                              activeSlashCmd,
                                                        )
                                                        .firstOrNull
                                                        ?.title;
                                                return GrassBagSmoothDisclosure(
                                                  expanded: hasTopRow,
                                                  fade: false,
                                                  child: !hasTopRow
                                                      ? const SizedBox.shrink()
                                                      : Padding(
                                                          padding: const EdgeInsets.only(bottom: 4),
                                                  child: Row(
                                                    children: [
                                                      if (activeSlashCmd != null)
                                                        Flexible(
                                                          child: Container(
                                                            key: const ValueKey(
                                                              'composer-active-slash-chip',
                                                            ),
                                                            padding: const EdgeInsets.fromLTRB(
                                                              7,
                                                              3,
                                                              4,
                                                              3,
                                                            ),
                                                            decoration: ShapeDecoration(
                                                              color: t.primarySoft,
                                                              shape: const StadiumBorder(),
                                                            ),
                                                            child: Row(
                                                              mainAxisSize: MainAxisSize.min,
                                                              children: [
                                                                Icon(
                                                                  CupertinoIcons.command,
                                                                  size: 10.5,
                                                                  color: t.primary,
                                                                ),
                                                                const SizedBox(width: 4),
                                                                Flexible(
                                                                  child: Text(
                                                                    matchedSlashTitle != null &&
                                                                            matchedSlashTitle
                                                                                .trim()
                                                                                .isNotEmpty
                                                                        ? '$activeSlashCmd · $matchedSlashTitle'
                                                                        : activeSlashCmd,
                                                                    maxLines: 1,
                                                                    overflow: TextOverflow.ellipsis,
                                                                    style: TextStyle(
                                                                      fontSize: 10.5,
                                                                      fontWeight: FontWeight.w600,
                                                                      color: t.primary,
                                                                    ),
                                                                  ),
                                                                ),
                                                                const SizedBox(width: 3),
                                                                GestureDetector(
                                                                  behavior: HitTestBehavior.opaque,
                                                                  onTap: () {
                                                                    HapticFeedback.selectionClick();
                                                                    final rest = val.text
                                                                        .substring(slashMatch!.end)
                                                                        .trimLeft();
                                                                    widget.controller.value =
                                                                        TextEditingValue(
                                                                      text: rest,
                                                                      selection:
                                                                          TextSelection.collapsed(
                                                                        offset: rest.length,
                                                                      ),
                                                                    );
                                                                  },
                                                                  child: Padding(
                                                                    padding: const EdgeInsets.symmetric(
                                                                      horizontal: 3,
                                                                      vertical: 1,
                                                                    ),
                                                                    child: Icon(
                                                                      CupertinoIcons.xmark,
                                                                      size: 10,
                                                                      color: t.primary,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                        ),
                                                      const Spacer(),
                                                      if (showCount) ...[
                                                        Text(
                                                          '$serializedLen 字',
                                                          style: TextStyle(
                                                            fontSize: 10.5,
                                                            fontWeight: FontWeight.w500,
                                                            fontFeatures: const [
                                                              FontFeature.tabularFigures(),
                                                            ],
                                                            color: warn ? t.warn : t.text3,
                                                          ),
                                                        ),
                                                        if (showWrapCode || showExpand)
                                                          const SizedBox(width: 8),
                                                      ],
                                                      if (showWrapCode) ...[
                                                        Tooltip(
                                                          message: '将粘贴的多行代码/日志包裹为 Markdown 代码块',
                                                          child: GrassBagSpringTap(
                                                            key: const ValueKey(
                                                              'composer-wrap-code-btn',
                                                            ),
                                                            onTap: _wrapPastedOrSelectedCodeInFence,
                                                            pressedScale: 0.92,
                                                            enablePointerGlow: false,
                                                            haptic: true,
                                                            minHitHeight: 34,
                                                            child: Container(
                                                              padding: const EdgeInsets.symmetric(
                                                                horizontal: 8.5,
                                                                vertical: 4.5,
                                                              ),
                                                              decoration: ShapeDecoration(
                                                                color: t.primarySoft,
                                                                shape: const StadiumBorder(),
                                                              ),
                                                              child: Row(
                                                                mainAxisSize: MainAxisSize.min,
                                                                children: [
                                                                  Icon(
                                                                    CupertinoIcons
                                                                        .chevron_left_slash_chevron_right,
                                                                    size: 11,
                                                                    color: t.primary,
                                                                  ),
                                                                  const SizedBox(width: 3.5),
                                                                  Text(
                                                                    '包裹代码块',
                                                                    style: TextStyle(
                                                                      fontSize: 10.5,
                                                                      fontWeight: FontWeight.w600,
                                                                      color: t.primary,
                                                                    ),
                                                                  ),
                                                                ],
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                        if (showExpand) const SizedBox(width: 6),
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
                                                            minHitHeight: 34,
                                                            child: Container(
                                                              padding: const EdgeInsets.symmetric(
                                                                horizontal: 9,
                                                                vertical: 4.5,
                                                              ),
                                                              decoration: ShapeDecoration(
                                                                color: t.fill1,
                                                                shape: const StadiumBorder(),
                                                              ),
                                                              child: Row(
                                                                mainAxisSize: MainAxisSize.min,
                                                                children: [
                                                                  Icon(
                                                                    CupertinoIcons
                                                                        .arrow_up_left_arrow_down_right,
                                                                    size: 11,
                                                                    color: t.text2,
                                                                  ),
                                                                  const SizedBox(width: 4),
                                                                  Text(
                                                                    '展开编辑',
                                                                    style: TextStyle(
                                                                      fontSize: 10.5,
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
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                            MediaQuery.removePadding(
                                              context: context,
                                              removeTop: true,
                                              removeBottom: true,
                                              removeLeft: true,
                                              removeRight: true,
                                              child: _buildEditor(
                                                scope: state.editorScope,
                                                enterToSend: state.enterToSend,
                                                maxLines: effectiveTextMaxLines,
                                                placeholder: composerPlaceholder,
                                                fallback: Scrollbar(
                                                controller: _inputScrollCtrl,
                                                notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
                                                radius: const Radius.circular(3),
                                                thickness: 2.5,
                                                child: Focus(
                                                canRequestFocus: false,
                                                skipTraversal: true,
                                                onKeyEvent: _handleComposerKeyEvent,
                                                child: _wrapEditableWithTokenClipboardActions(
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
                                                contextMenuBuilder: _buildTokenAwareContextMenu(),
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
                                                hintText: composerPlaceholder,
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
                                            ),
                                            ),
                                            ),
                                            ValueListenableBuilder<TextEditingValue>(
                                              valueListenable: widget.controller,
                                              builder: (ctx, val, _) {
                                                final slashArgHint =
                                                    ChatComposerDock.slashCommandArgumentHintFor(
                                                  val.text,
                                                );
                                                return GrassBagSmoothDisclosure(
                                                  expanded: slashArgHint != null,
                                                  fade: false,
                                                  child: slashArgHint == null
                                                      ? const SizedBox.shrink()
                                                      : Padding(
                                                          padding: const EdgeInsets.only(top: 4),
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
                              final veryTightRow = rowBox.maxWidth < 240;
                              final tightRow = rowBox.maxWidth < 356;
                              final showInlineRing = !veryTightRow;
                              return Row(
                            children: [
                              // Clean borderless Apple iOS 27 concentric '+' orb inside the floating glass composer
                              // (ZERO nested wireframe rings — rotates 45° into accented '×' when open!
                              // Long-press lifts orb & opens one-thumb iOS Liquid Glass quick-action menu!)
                              () {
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
                                  return _ComposerOpticalPill(
                                    isCircle: true,
                                    width: 36,
                                    height: 36,
                                    alignment: Alignment.center,
                                    accentTint: _plusOpen ? t.primary : null,
                                    child: plusIcon,
                                  );
                                }
                                final plusBtn = GrassBagGlassLongPressTrigger(
                                  tier: state.glassTier,
                                  isCircle: true,
                                  onWillOpen: () {
                                    if (_plusOpen) _setPlusOpen(false);
                                  },
                                  menuBuilder: _buildPlusLongPressMenu,
                                  liftedBuilder: (_) => buildPlusVisual(),
                                  child: GrassBagSpringTap(
                                    key: const ValueKey('composer-plus-btn'),
                                    minHitWidth: hitSize,
                                    minHitHeight: hitSize,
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
                                    label: _plusOpen ? '收起快捷面板' : '添加附件、引用与快捷选项',
                                    child: plusBtn,
                                  ),
                                );
                              }(),
                              SizedBox(width: 6 - inset),

                              // Concentric Model & Effort Pill (`height: 36`, `radius: 18 = 28 - 10`)
                              // Short tap opens full Model Sheet; Long-press lifts pill & blooms
                              // Apple iOS 27 Liquid Glass Thinking-Effort & Quick-Switch menu!
                              Expanded(
                                child: LayoutBuilder(
                                  builder: (ctx, modelSlotBox) {
                                    final slotW = modelSlotBox.maxWidth;
                                    return Align(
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
                                      final showEffortChip = effortBadge != null &&
                                          !veryTightRow &&
                                          slotW >= 124;
                                      Widget buildModelPillVisual() {
                                        final compactPill = slotW < 72;
                                        final iconOnlyPill = slotW < 44;
                                        final ultraNarrowPill = slotW < 28;
                                        final pillRow = Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(pillIcon, size: 13.5, color: pillIconColor),
                                            if (!iconOnlyPill) ...[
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
                                            ],
                                            if (!compactPill) ...[
                                              const SizedBox(width: 3),
                                              Icon(CupertinoIcons.chevron_down, size: 11, color: t.text3),
                                            ],
                                          ],
                                        );
                                        return _ComposerOpticalPill(
                                          isPill: true,
                                          height: 36,
                                          padding: EdgeInsets.symmetric(
                                            horizontal: ultraNarrowPill
                                                ? 0
                                                : (compactPill ? 6 : (tightRow ? 9 : 11)),
                                          ),
                                          child: ultraNarrowPill
                                              ? FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  alignment: Alignment.center,
                                                  child: Padding(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6),
                                                    child: pillRow,
                                                  ),
                                                )
                                              : pillRow,
                                        );
                                      }
                                      Widget buildEffortPillVisual() {
                                        return _ComposerOpticalPill(
                                          isPill: true,
                                          height: 36,
                                          alignment: Alignment.center,
                                          accentTint: t.primary,
                                          padding: EdgeInsets.symmetric(
                                            horizontal: tightRow ? 8.5 : 10,
                                          ),
                                          child: AnimatedSize(
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 180),
                                            ),
                                            curve: Curves.easeOutCubic,
                                            alignment: Alignment.centerLeft,
                                            child: AnimatedSwitcher(
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 200),
                                            ),
                                            switchInCurve: GrassBagMotion.nonOverlappingInCurve,
                                            switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
                                            transitionBuilder: (child, anim) => FadeTransition(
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
                                                if (state.activeEffortDepth >= 0 && !tightRow) ...[
                                                  GrassBagEffortDepthBars(
                                                    level: state.activeEffortDepth,
                                                    activeColor: t.primary,
                                                    inactiveColor: t.primary.withValues(alpha: 0.24),
                                                    compact: true,
                                                  ),
                                                  const SizedBox(width: 4),
                                                ],
                                                Text(
                                                  effortBadge!,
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
                                        );
                                      }
                                      return Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Flexible(
                                            child: Tooltip(
                                              message: '点击切换模型 · 长按快捷切换',
                                              child: GrassBagGlassLongPressTrigger(
                                                key: const ValueKey('composer-model-pill-trigger'),
                                                tier: state.glassTier,
                                                anticipationBorderRadius: 18.0,
                                                onWillOpen: () {
                                                  if (_plusOpen) _setPlusOpen(false);
                                                },
                                                menuBuilder: _buildModelLongPressMenu,
                                                liftedBuilder: (_) => buildModelPillVisual(),
                                                child: GrassBagSpringTap(
                                                  key: const ValueKey('composer-model-pill'),
                                                  minHitWidth: hitSize,
                                                  minHitHeight: hitSize,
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
                                            ),
                                          ),
                                          if (showEffortChip || slotW >= 96)
                                            _AnimatedToolbarSlot(
                                              visible: showEffortChip,
                                              child: !showEffortChip
                                                  ? const SizedBox.shrink()
                                                  : Padding(
                                                    padding: const EdgeInsets.only(left: 6),
                                                    child: Semantics(
                                                      button: state.canCycleEffort,
                                                      label: '思考深度：$effortBadge',
                                                      hint: state.canCycleEffort
                                                          ? '点击或长按滑动选择思考深度'
                                                          : null,
                                                      child: Tooltip(
                                                        message: state.canCycleEffort
                                                            ? '思考深度：$effortBadge · 点击或长按滑动切换'
                                                            : '思考深度：$effortBadge',
                                                        child: GrassBagGlassLongPressTrigger(
                                                          key: const ValueKey('composer-effort-chip-trigger'),
                                                          tier: state.glassTier,
                                                          enabled: state.canCycleEffort,
                                                          anticipationBorderRadius: 18.0,
                                                          onWillOpen: () {
                                                            if (_plusOpen) _setPlusOpen(false);
                                                          },
                                                          menuBuilder: _buildEffortLongPressMenu,
                                                          liftedBuilder: (_) => buildEffortPillVisual(),
                                                          child: Builder(
                                                            builder: (effortAnchorCtx) => GrassBagSpringTap(
                                                              key: const ValueKey('composer-effort-chip'),
                                                              minHitWidth: hitSize,
                                                              minHitHeight: hitSize,
                                                              enabled: state.canCycleEffort,
                                                              onTap: () {
                                                                if (state.canCycleEffort) {
                                                                  _openEffortQuickPicker(effortAnchorCtx);
                                                                }
                                                              },
                                                              pressedScale: 0.92,
                                                              enablePointerGlow: false,
                                                              haptic: true,
                                                              child: buildEffortPillVisual(),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                          ),
                                        ],
                                      );
                                    }(),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(width: 6),

                              // Isolated RepaintBoundary Context Ring (smooth horizontal slot morph!)
                              _AnimatedToolbarSlot(
                                visible: showInlineRing,
                                child: _ComposerContextRingButton(
                                  onBeforeOpen: () {
                                    if (_plusOpen) _setPlusOpen(false);
                                  },
                                ),
                              ),

                              // Concentric Action Orb (Send / Steer / Queue / Stop / Mic when voice is available)
                              () {
                                final voiceAvailable = state.speechConfigured ||
                                    GrassBagNativeBridge.instance.hasNativeChannel;
                                final isStopOrb = state.isStopping || (state.isStreaming && (!hasText || _submitting));
                                final isOfflineDraft = !state.isDshConnected && !state.isStreaming;
                                final showPrimarySpinner = _submitting && !isStopOrb;
                                final marked = widget.controller.value.composing;
                                final composing = marked.isValid && !marked.isCollapsed;
                                final orbEnabled = !state.isStopping && (isStopOrb ||
                                    (!_submitting && !composing && (hasText || voiceAvailable)));
                                final primaryActive = !isStopOrb && ((hasText && !isOfflineDraft) || showPrimarySpinner);
                                final role = state.isStopping ? 'stopping'
                                    : isStopOrb ? 'stop'
                                    : showPrimarySpinner ? 'sending'
                                    : hasText || !voiceAvailable ? 'send' : 'mic';
                                final orbLabel = switch (role) {
                                  'stopping' => '正在停止生成',
                                  'stop' => '停止生成',
                                  'sending' => '正在发送',
                                  'mic' => '语音输入',
                                  _ when composing => '请先确认输入法候选词',
                                  _ when state.isStreaming => state.busyEnterMode == 'steer' ? '发送插话' : '发送到待发队列',
                                  _ => '发送消息',
                                };
                                final hint = !orbEnabled ? null
                                    : isStopOrb ? '长按可停止并撤回消息'
                                    : !hasText ? null
                                    : state.isStreaming ? '长按可停止当前生成或选择发送方式'
                                    : isOfflineDraft ? '主机未连接，发送前将检查连接'
                                    : '长按更多发送方式';
                                // One symbol at a time, even during a transition. Only the incoming
                                // glyph animates, leaving the glass, hit target and editor mounted.
                                final orbChild = TweenAnimationBuilder<double>(
                                  key: ValueKey(role),
                                  tween: Tween(begin: 0.86, end: 1),
                                  duration: GrassBagMotion.duration(context, const Duration(milliseconds: 155)),
                                  curve: Curves.easeOutCubic,
                                  builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
                                  child: showPrimarySpinner || state.isStopping
                                      ? GrassBagActivityIndicator(
                                          radius: 7,
                                          color: state.isStopping ? t.err : t.onPrimary,
                                        )
                                      : Icon(
                                          isStopOrb ? CupertinoIcons.stop_fill
                                              : role == 'mic' ? CupertinoIcons.mic_fill : CupertinoIcons.arrow_up,
                                          size: isStopOrb ? 14 : hasText ? 17 : 16.5,
                                          color: isStopOrb ? t.err
                                              : hasText ? (isOfflineDraft ? t.warn : t.onPrimary)
                                              : voiceAvailable ? t.text : t.text3,
                                        ),
                                );
                                void handleOrbTap() {
                                  if (!mounted || !orbEnabled) return;
                                  final current = ref.read(appProvider);
                                  if (current.isStopping || current.isStreaming != state.isStreaming ||
                                      _editorScope(current) != state.editorScope) {
                                    return;
                                  }
                                  final hasDraftNow = widget.controller.text.trim().isNotEmpty ||
                                      current.pendingAttachments.isNotEmpty;
                                  if (hasDraftNow != hasText) return;
                                  if (isStopOrb) {
                                    if (_sendTapGuard?.isActive == true) return;
                                    HapticFeedback.lightImpact();
                                    _flushDraftSync();
                                    ctrl.cancelStreaming();
                                  } else if (_submitting || state.isStopping) {
                                    return;
                                  } else if (hasText) {
                                    // Guard 320ms right after stream end so a tap aimed at Stop/Steer
                                    // never fires an unintended immediate turn send!
                                    if (!state.isStreaming &&
                                        DateTime.now().millisecondsSinceEpoch -
                                                _lastStreamEndedAtMs <
                                            320) {
                                      return;
                                    }
                                    unawaited(_submit());
                                  } else if (voiceAvailable) {
                                    if (_sendTapGuard?.isActive == true) return;
                                    // Guard 450ms after streaming ends so a late tap aimed at the
                                    // Stop button never unexpectedly opens the Voice Input sheet!
                                    if (DateTime.now().millisecondsSinceEpoch - _lastStreamEndedAtMs <
                                        450) {
                                      return;
                                    }
                                    _openVoiceInput();
                                  }
                                }
                                Widget buildActionOrbVisual() {
                                  final restingTint = isStopOrb
                                      ? t.errSoft
                                      : (hasText && isOfflineDraft ? t.warnSoft : null);
                                  return SizedBox(
                                    width: 36,
                                    height: 36,
                                    child: Stack(
                                      fit: StackFit.expand,
                                      alignment: Alignment.center,
                                      children: [
                                        GrassBagFresnelGlassSurface(
                                          isCircle: true,
                                          innerWell: true,
                                          interactive: orbEnabled && !primaryActive,
                                          width: 36,
                                          height: 36,
                                          tintColor: restingTint,
                                          child: const SizedBox.shrink(),
                                        ),
                                        IgnorePointer(
                                          child: TweenAnimationBuilder<double>(
                                            tween: Tween<double>(end: primaryActive ? 1.0 : 0.0),
                                            duration: GrassBagMotion.duration(
                                              context,
                                              const Duration(milliseconds: 160),
                                            ),
                                            curve: Curves.easeOutCubic,
                                            builder: (_, alpha, __) {
                                              if (alpha <= 0.004) return const SizedBox.shrink();
                                              return DecoratedBox(
                                                decoration: ShapeDecoration(
                                                  gradient: LinearGradient(
                                                    begin: Alignment.topLeft,
                                                    end: Alignment.bottomRight,
                                                    colors: [
                                                      Color.lerp(
                                                        t.primaryHi,
                                                        Colors.white,
                                                        t.isDark ? 0.18 : 0.24,
                                                      )!
                                                          .withValues(alpha: alpha),
                                                      t.primaryHi.withValues(alpha: alpha),
                                                      t.primary.withValues(alpha: alpha),
                                                    ],
                                                    stops: const [0.0, 0.45, 1.0],
                                                  ),
                                                  shape: CircleBorder(
                                                    side: BorderSide(
                                                      color: Colors.white.withValues(
                                                        alpha: (t.isDark ? 0.34 : 0.54) * alpha,
                                                      ),
                                                      width: 0.7,
                                                    ),
                                                  ),
                                                  shadows: [
                                                    BoxShadow(
                                                      color: t.primary.withValues(
                                                        alpha: (t.isDark ? 0.28 : 0.20) * alpha,
                                                      ),
                                                      blurRadius: 10,
                                                      offset: const Offset(0, 3),
                                                    ),
                                                  ],
                                                ),
                                                child: DecoratedBox(
                                                  decoration: ShapeDecoration(
                                                    gradient: RadialGradient(
                                                      center: const Alignment(-0.35, -0.52),
                                                      radius: 0.82,
                                                      colors: [
                                                        Colors.white.withValues(
                                                          alpha: (t.isDark ? 0.34 : 0.42) * alpha,
                                                        ),
                                                        Colors.white.withValues(alpha: 0.0),
                                                      ],
                                                    ),
                                                    shape: const CircleBorder(),
                                                  ),
                                                ),
                                              );
                                            },
                                          ),
                                        ),
                                        Center(child: orbChild),
                                      ],
                                    ),
                                  );
                                }
                                final canLongPress = !state.isStopping && !_submitting && !composing;
                                return Tooltip(
                                  message: hint == null ? orbLabel : '$orbLabel · $hint',
                                  excludeFromSemantics: true,
                                  child: Semantics(
                                    button: true,
                                    enabled: orbEnabled,
                                    label: orbLabel,
                                    hint: hint,
                                    child: GrassBagGlassLongPressTrigger(
                                      tier: state.glassTier,
                                      isCircle: true,
                                      enabled: canLongPress,
                                      onWillOpen: () {
                                        if (_plusOpen) _setPlusOpen(false);
                                      },
                                      menuBuilder: (ctx) => isStopOrb
                                          ? _buildStopOrbLongPressMenu(ctx)
                                          : _buildSendOrbLongPressMenu(ctx, hasText: hasText),
                                      liftedBuilder: (_) => buildActionOrbVisual(),
                                      // Cancel a pointer sequence if its original action disappears
                                      // (e.g. the draft was cleared, the turn ended or the host changed).
                                      child: KeyedSubtree(
                                        key: ValueKey((state.editorScope, role, state.isStreaming, orbEnabled)),
                                        child: GrassBagSpringTap(
                                          key: const ValueKey('composer-action-btn'),
                                          minHitWidth: hitSize,
                                          minHitHeight: hitSize,
                                          enabled: orbEnabled,
                                          enablePointerGlow: false,
                                          pressedScale: orbEnabled ? 0.88 : 1.0,
                                          onTap: handleOrbTap,
                                          child: buildActionOrbVisual(),
                                        ),
                                      ),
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
                  ),
                ),
                ],
              );
                // CRITICAL: Keep the widget tree structure 100% invariant whenever `dockBox.maxHeight`
                // is bounded! Conditionally wrapping/unwrapping `dockBody` in `SingleChildScrollView`
                // when `isTightDock` flips across the 430dp/290dp threshold unmounts `TextField` and
                // destroys Android/iOS `TextInputConnection` (making it impossible to type text while
                // attachments are present and the soft keyboard opens!). Only toggle scroll physics.
                if (dockBox.maxHeight.isFinite) {
                  final allowDockScroll = isTightDock && !showExpandedTakeover;
                  return ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: math.max(80.0, maxDockH)),
                    child: SingleChildScrollView(
                      clipBehavior: Clip.none,
                      physics: allowDockScroll
                          ? const ClampingScrollPhysics()
                          : const NeverScrollableScrollPhysics(),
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
      },
    );
  }
}

// Keep the floating 42dp navigation control and its 10dp gap outside
// the height reporter. With a keyboard and large text the question may
// fill the entire dock. Never push the response row behind the keyboard.

/// Pure-Alpha `ShaderMask(BlendMode.dstIn)` horizontal rail fade so attachment and
/// detached reference capsules melt smoothly at the trailing composer edge with zero hard cut.
class _ComposerAlphaFadeRail extends StatelessWidget {
  const _ComposerAlphaFadeRail({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) {
          final w = rect.width;
          final fadeStart = w > 40 ? ((w - 22.0) / w).clamp(0.75, 0.96) : 0.88;
          return LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: const [Colors.white, Colors.white, Colors.transparent],
            stops: [0.0, fadeStart, 1.0],
          ).createShader(rect);
        },
        child: child,
      ),
    );
  }
}

/// Optical Apple Liquid Glass secondary pill/orb inside the floating composer dock:
/// translucent crystal fill + 135° specular top-left rim + soft top meniscus sheen.
class _ComposerOpticalPill extends StatelessWidget {
  const _ComposerOpticalPill({
    required this.child,
    this.isPill = false,
    this.isCircle = false,
    this.accentTint,
    this.width,
    this.height,
    this.padding,
    this.alignment,
  });

  final Widget child;
  final bool isPill;
  final bool isCircle;
  final Color? accentTint;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isDark = t.isDark;
    final ShapeBorder shape = isCircle ? const CircleBorder() : const StadiumBorder();
    final Color? accent = accentTint;
    final Gradient fillGradient = accent != null
        ? LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? [
                    Color.lerp(accent, Colors.white, 0.16)!.withValues(alpha: 0.25),
                    accent.withValues(alpha: 0.13),
                  ]
                : [
                    Color.lerp(Colors.white, accent, 0.10)!.withValues(alpha: 0.86),
                    Color.lerp(const Color(0xFFEDF5FE), accent, 0.12)!.withValues(alpha: 0.72),
                  ],
          )
        : LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? [
                    Colors.white.withValues(alpha: 0.12),
                    Colors.white.withValues(alpha: 0.055),
                  ]
                : [
                    Colors.white.withValues(alpha: 0.84),
                    const Color(0xFFF0F6FD).withValues(alpha: 0.64),
                  ],
          );
    return DecoratedBox(
      decoration: ShapeDecoration(
        gradient: fillGradient,
        shape: shape,
      ),
      child: CustomPaint(
        foregroundPainter: _ComposerOpticalRimPainter(
          isDark: isDark,
          isPill: isPill,
          isCircle: isCircle,
          accent: accent ?? t.primaryHi,
          prominentShell: false,
        ),
        child: Container(
          width: width,
          height: height,
          padding: padding,
          alignment: alignment,
          child: child,
        ),
      ),
    );
  }
}

class _ComposerOpticalRimPainter extends CustomPainter {
  const _ComposerOpticalRimPainter({
    required this.isDark,
    this.borderRadius = 28.0,
    this.isPill = false,
    this.isCircle = false,
    required this.accent,
    this.prominentShell = false,
  });

  final bool isDark;
  final double borderRadius;
  final bool isPill;
  final bool isCircle;
  final Color accent;
  final bool prominentShell;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1.0 || size.height <= 1.0) return;
    final rect = Offset.zero & size;
    final side = (size.width + size.height) * 0.5;
    final diagRect = Rect.fromCenter(center: rect.center, width: side, height: side);
    final ShapeBorder shape = isCircle
        ? const CircleBorder()
        : (isPill
            ? const StadiumBorder()
            : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius)));

    // 1. Curved top-edge liquid meniscus catchlight
    final clipPath = shape.getOuterPath(rect);
    canvas.save();
    canvas.clipPath(clipPath);
    final sheenH = math.min(size.height * (prominentShell ? 0.24 : 0.36), prominentShell ? 24.0 : 14.0);
    final sheenRect = Rect.fromLTWH(0, 0, size.width, sheenH);
    canvas.drawRect(
      sheenRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.white.withValues(
              alpha: isDark
                  ? (prominentShell ? 0.14 : 0.11)
                  : (prominentShell ? 0.62 : 0.50),
            ),
            Colors.white.withValues(alpha: isDark ? 0.02 : 0.10),
            Colors.transparent,
          ],
          stops: const [0.0, 0.44, 1.0],
        ).createShader(sheenRect),
    );
    canvas.restore();

    // 2. Light-mode delicate cool refractive outer edge
    if (!isDark) {
      final outerPath = shape.getOuterPath(rect.deflate(0.3));
      canvas.drawPath(
        outerPath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.6
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              const Color(0xFF164870).withValues(alpha: prominentShell ? 0.14 : 0.11),
              const Color(0xFF164870).withValues(alpha: prominentShell ? 0.08 : 0.06),
            ],
          ).createShader(diagRect),
      );
    }

    // 3. 135° directional Fresnel specular rim
    final inset = isDark ? 0.45 : 0.85;
    final rimPath = shape.getOuterPath(rect.deflate(inset));
    final coolIce = Color.lerp(Colors.white, accent, isDark ? 0.24 : 0.08)!;
    final colors = isDark
        ? [
            coolIce.withValues(alpha: prominentShell ? 0.38 : 0.28),
            coolIce.withValues(alpha: prominentShell ? 0.16 : 0.11),
            Colors.white.withValues(alpha: 0.025),
            Colors.white.withValues(alpha: 0.03),
            coolIce.withValues(alpha: prominentShell ? 0.16 : 0.11),
          ]
        : [
            Colors.white.withValues(alpha: prominentShell ? 0.96 : 0.90),
            const Color(0xFFEAF5FF).withValues(alpha: prominentShell ? 0.74 : 0.62),
            Colors.white.withValues(alpha: 0.18),
            Colors.white.withValues(alpha: 0.30),
            const Color(0xFFE0F1FF).withValues(alpha: prominentShell ? 0.58 : 0.48),
          ];
    canvas.drawPath(
      rimPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = isDark ? (prominentShell ? 0.95 : 0.8) : (prominentShell ? 1.1 : 0.95)
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
          stops: const [0.0, 0.24, 0.50, 0.78, 1.0],
        ).createShader(diagRect),
    );
  }

  @override
  bool shouldRepaint(covariant _ComposerOpticalRimPainter oldDelegate) =>
      oldDelegate.isDark != isDark ||
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.isPill != isPill ||
      oldDelegate.isCircle != isCircle ||
      oldDelegate.accent != accent ||
      oldDelegate.prominentShell != prominentShell;
}
class _ComposerAccessorySpace extends StatelessWidget {
  const _ComposerAccessorySpace({required this.navigation, required this.child});

  final Widget? navigation;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (_, room) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (navigation != null && room.maxHeight >= 52) navigation!,
            Flexible(child: child),
          ],
        ),
      );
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
            Expanded(
              child: LayoutBuilder(builder: (context, box) {
                final multiline = trailingText.contains('\n');
                final stack = multiline || box.maxWidth < 192 || MediaQuery.textScalerOf(context).scale(14) > 17;
                final name =
                    Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.text));
                final value = Text(
                  trailingText,
                  textAlign: stack ? TextAlign.start : TextAlign.end,
                  maxLines: multiline ? null : (stack ? 2 : 1),
                  overflow: multiline ? TextOverflow.visible : TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: warnTrailing ? FontWeight.w600 : FontWeight.w400,
                    color: warnTrailing ? t.warn : t.text3,
                  ),
                );
                if (stack) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [name, value],
                  );
                }
                return Row(children: [
                  ConstrainedBox(constraints: BoxConstraints(maxWidth: box.maxWidth * 0.64), child: name),
                  const SizedBox(width: 8),
                  Expanded(child: value),
                ]);
              }),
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

double get _composerHitSize => defaultTargetPlatform == TargetPlatform.android ? 48 : 44;
bool get _useAndroidPlusDeck => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

class _ComposerShortcut extends StatelessWidget {
  const _ComposerShortcut({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.hint,
    this.highlighted = false,
  });

  final String label;
  final String? hint;
  final IconData icon;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final color = highlighted ? t.primary : t.text;
    return Semantics(
      button: true,
      hint: hint,
      child: GrassBagSpringTap(
        pressedScale: 0.97,
        haptic: true,
        minHitHeight: _composerHitSize,
        onTap: onTap,
        child: GrassBagFresnelGlassSurface(
          borderRadius: 18,
          innerWell: true,
          interactive: true,
          tintColor: highlighted ? t.primarySoft : null,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: color),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One material and one scrollable: opening tools replaces the shortcuts, never the editor.
class _PlusDeckContent extends ConsumerStatefulWidget {
  const _PlusDeckContent({
    required this.onClose,
    required this.onCloseForRoute,
    required this.onOpenTerminal,
    this.onOpenExpandedEditor,
    this.onOpenVoice,
    required this.onTriggerMention,
    required this.onTriggerSlash,
    required this.mentionMenu,
  });

  final VoidCallback onClose;
  final VoidCallback onCloseForRoute;
  final VoidCallback onOpenTerminal;
  final VoidCallback? onOpenExpandedEditor;
  final VoidCallback? onOpenVoice;
  final VoidCallback onTriggerMention;
  final VoidCallback onTriggerSlash;
  final GrassBagLongPressMenuSpec Function(BuildContext) mentionMenu;

  @override
  ConsumerState<_PlusDeckContent> createState() => _PlusDeckContentState();
}

class _PlusDeckContentState extends ConsumerState<_PlusDeckContent> {
  bool _tools = false;

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          activePreset: s.activePreset,
          activePermission: s.composerPermission,
          permissionLabel: s.composerPermissionLabel,
          stagedPermission: ordinaryStagedPermissionCopy(s),
          planMode: s.selectedPlanMode,
          teamMode: s.teamMode,
          isTemporaryChat: s.isTemporaryChat,
          hostIsLocal: s.activeHost.isLocal,
          glassTier: s.glassTier,
          scope: s.chatScope,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final perm = slice.activePermission;
    final stagedPermission = slice.stagedPermission;
    final permissionDetail = stagedPermission == null
        ? slice.permissionLabel
        : '${stagedPermission.current}\n${stagedPermission.next}';
    final isMobileCameraCapable = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);

    void chooseProject() {
      if (!mounted || ref.read(appProvider).chatScope != slice.scope) return;
      widget.onCloseForRoute();
      unawaited(showChatProjectPicker(context, ref, slice.scope));
    }

    if (_useAndroidPlusDeck) {
      void inScope(VoidCallback run) {
        if (mounted && ref.read(appProvider).chatScope == slice.scope) run();
      }

      VoidCallback routed(VoidCallback run) => () => inScope(() {
        widget.onCloseForRoute();
        run();
      });

      return AndroidComposerPlus(
        key: ValueKey(slice.scope),
        showingTools: _tools,
        tier: slice.glassTier,
        shortcuts: [
          AndroidPlusAction('gallery', '相册', CupertinoIcons.photo_on_rectangle,
              routed(() => ctrl.pickComposerAttachment(source: 'gallery'))),
          AndroidPlusAction('camera', '拍照', CupertinoIcons.camera,
              routed(() => ctrl.pickComposerAttachment(source: 'camera'))),
          AndroidPlusAction('file', '文件', CupertinoIcons.folder,
              routed(() => ctrl.pickComposerAttachment(source: 'file'))),
          AndroidPlusAction('terminal', '终端', CupertinoIcons.chevron_left_slash_chevron_right,
              routed(widget.onOpenTerminal)),
          AndroidPlusAction('reference', '引用', CupertinoIcons.at,
              () => inScope(widget.onTriggerMention),
              accessibleLabel: slice.isTemporaryChat ? '引用沙箱文件' : '引用文件 / 会话',
              wrap: (control) => GrassBagGlassLongPressTrigger(
                tier: slice.glassTier,
                anticipationBorderRadius: 13,
                menuBuilder: widget.mentionMenu,
                child: control,
              )),
          AndroidPlusAction('command', '快捷指令', CupertinoIcons.command, () => inScope(widget.onTriggerSlash)),
          if (widget.onOpenVoice case final voice?)
            AndroidPlusAction('voice', '语音输入', CupertinoIcons.mic, routed(voice)),
          AndroidPlusAction('more', '更多', CupertinoIcons.ellipsis_circle,
              () => inScope(() => setState(() => _tools = true)), accessibleLabel: '更多写作工具'),
        ],
        modeActions: [
          AndroidPlusAction('permission', '操作权限',
              perm.risky ? CupertinoIcons.exclamationmark_shield : CupertinoIcons.lock_shield,
              routed(() => showPermissionSheet(context, ref)),
              detail: permissionDetail, warning: perm.risky),
          AndroidPlusAction('plan', '计划模式', CupertinoIcons.list_bullet_indent,
              () => inScope(() => unawaited(ctrl.setPlanMode(!ref.read(appProvider).selectedPlanMode))),
              value: slice.planMode),
        ],
        additionalActions: [
          AndroidPlusAction('back', '返回常用', CupertinoIcons.chevron_left, () => setState(() => _tools = false)),
          AndroidPlusAction('preset', '角色预设', CupertinoIcons.compass,
              routed(() => showPresetSheet(context, ref)), detail: slice.activePreset.name),
          if (ctrl.chatProject == null)
            AndroidPlusAction('miniapp', '关联小程序', CupertinoIcons.square_stack_3d_up,
                chooseProject, detail: '首次修改需审阅'),
          if (widget.onOpenExpandedEditor case final editor?)
            AndroidPlusAction('editor', '全屏长文编辑',
                CupertinoIcons.arrow_up_left_arrow_down_right, routed(editor)),
          AndroidPlusAction('team', 'Agent Team 协作', CupertinoIcons.person_2,
              () => inScope(() => unawaited(ctrl.setTeamMode(!ref.read(appProvider).teamMode))),
              value: slice.teamMode),
          if (slice.hostIsLocal && GrassBagNativeBridge.instance.isAndroidNative)
            AndroidPlusAction('phone', '操控本机屏幕', CupertinoIcons.device_phone_portrait,
                () => inScope(() {
                  widget.onClose();
                  ctrl.insertComposerQuote(
                    '请使用手机屏幕操控能力（无障碍 / Shizuku / ADB）帮我在本机完成以下操作：',
                    sourceLabel: 'Android 真机操控',
                  );
                }),
                detail: '填入指令模板'),
        ],
      );
    }

    void closeForTool() {
      if (GrassBagAppleNativeUi.isIosOrIpad && !slice.isTemporaryChat) {
        widget.onCloseForRoute();
      } else {
        widget.onClose();
      }
    }

    Widget action(String id, String title, IconData icon, VoidCallback run, {String? hint}) {
      return Semantics(
        hint: hint,
        child: TextButton(
          key: ValueKey('composer-plus-$id'),
          onPressed: run,
          style: TextButton.styleFrom(
            foregroundColor: t.text,
            minimumSize: Size(_composerHitSize, _composerHitSize),
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(icon, size: 18, color: t.primary),
            const SizedBox(width: 7),
            Flexible(child: Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600))),
          ]),
        ),
      );
    }

    return SingleChildScrollView(
      key: ValueKey(_tools),
      primary: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_tools) ...[
              Row(
                children: [
                  Expanded(
                    child: _PlusQuickAction(
                      icon: CupertinoIcons.photo_fill,
                      color: t.primary,
                      label: isMobileCameraCapable ? '相册' : '图片',
                      onTap: () {
                        closeForTool();
                        ctrl.pickComposerAttachment(source: 'gallery');
                      },
                    ),
                  ),
                  if (isMobileCameraCapable) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: _PlusQuickAction(
                        icon: CupertinoIcons.camera_fill,
                        color: t.dusk,
                        label: '拍照',
                        onTap: () {
                          closeForTool();
                          ctrl.pickComposerAttachment(source: 'camera');
                        },
                      ),
                    ),
                  ],
                  const SizedBox(width: 8),
                  Expanded(
                    child: _PlusQuickAction(
                      icon: CupertinoIcons.doc_fill,
                      color: t.ok,
                      label: '文件',
                      onTap: () {
                        closeForTool();
                        ctrl.pickComposerAttachment(source: 'file');
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _PlusQuickAction(
                      icon: CupertinoIcons.chevron_left_slash_chevron_right,
                      color: Color.lerp(t.text2, t.primary, 0.35)!,
                      label: '终端',
                      onTap: () {
                        closeForTool();
                        widget.onOpenTerminal();
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: GrassBagGlassLongPressTrigger(
                      tier: slice.glassTier,
                      anticipationBorderRadius: 18,
                      menuBuilder: widget.mentionMenu,
                      child: _ComposerShortcut(
                        key: const ValueKey('composer-plus-reference'),
                        label: slice.isTemporaryChat ? '引用沙箱文件' : '引用文件 / 会话',
                        hint: '长按快捷选文件',
                        icon: CupertinoIcons.at,
                        highlighted: true,
                        onTap: widget.onTriggerMention,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _ComposerShortcut(
                      key: const ValueKey('composer-plus-command'),
                      label: '快捷指令 /',
                      icon: CupertinoIcons.command,
                      onTap: widget.onTriggerSlash,
                    ),
                  ),
                ],
              ),
              Divider(color: t.sep, height: 10, indent: 8, endIndent: 8),
              Row(children: [
                if (widget.onOpenVoice != null)
                  Expanded(
                    child: action('voice', '语音输入', CupertinoIcons.mic_fill, () {
                      closeForTool();
                      widget.onOpenVoice!();
                    }),
                  ),
                Expanded(
                  child: action(
                    'more',
                    '更多',
                    CupertinoIcons.ellipsis_circle,
                    () => setState(() => _tools = true),
                    hint: '查看角色、操作权限、长文编辑和计划模式',
                  ),
                ),
              ]),
              if (perm.risky)
                Text('当前权限：${perm.name}',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: t.warn, fontSize: 12, fontWeight: FontWeight.w600)),
            ] else ...[
              action('back', '返回常用', CupertinoIcons.chevron_left, () => setState(() => _tools = false)),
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
                      closeForTool();
                      showPresetSheet(context, ref);
                    },
                  ),
                  if (ctrl.chatProject == null) ...[
                    Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                    KeyedSubtree(
                      key: const ValueKey('composer-plus-miniapp'),
                      child: _PopoverActionRow(
                        icon: CupertinoIcons.square_stack_3d_up,
                        iconColor: t.primary,
                        title: '关联小程序',
                        trailingText: '首次修改需审阅',
                        onTap: chooseProject,
                      ),
                    ),
                  ],
                  Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                  _PopoverActionRow(
                    icon: perm.risky
                        ? CupertinoIcons.exclamationmark_shield_fill
                        : (perm.id == 'read-only'
                            ? CupertinoIcons.lock_shield_fill
                            : CupertinoIcons.checkmark_shield_fill),
                    iconColor: perm.risky ? t.warn : (perm.id == 'read-only' ? t.text2 : t.ok),
                    title: '操作权限',
                    trailingText: permissionDetail,
                    warnTrailing: perm.risky,
                    onTap: () {
                      closeForTool();
                      showPermissionSheet(context, ref);
                    },
                  ),
                  if (widget.onOpenExpandedEditor != null) ...[
                    Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                    _PopoverActionRow(
                      icon: CupertinoIcons.arrow_up_left_arrow_down_right,
                      iconColor: t.primary,
                      title: '全屏长文编辑',
                      trailingText: '沉浸输入',
                      onTap: () {
                        closeForTool();
                        widget.onOpenExpandedEditor!();
                      },
                    ),
                  ],
                  Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                  _PopoverActionRow(
                    icon: CupertinoIcons.person_2_fill,
                    iconColor: slice.teamMode ? t.ok : t.primary,
                    title: 'Agent Team 协作',
                    trailingText: slice.teamMode ? '已开启' : '多代理并行',
                    onTap: () {
                      unawaited(ctrl.setTeamMode(!slice.teamMode));
                    },
                  ),
                  if (slice.hostIsLocal && GrassBagNativeBridge.instance.isAndroidNative) ...[
                    Divider(height: 0.5, indent: 52, endIndent: 12, color: t.sep),
                    _PopoverActionRow(
                      icon: CupertinoIcons.device_phone_portrait,
                      iconColor: t.ok,
                      title: '操控本机屏幕',
                      trailingText: '填入指令模板',
                      onTap: () {
                        widget.onClose();
                        ctrl.insertComposerQuote(
                          '请使用手机屏幕操控能力（无障碍 / Shizuku / ADB）帮我在本机完成以下操作：',
                          sourceLabel: 'Android 真机操控',
                        );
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
                        unawaited(ctrl.setPlanMode(!ref.read(appProvider).selectedPlanMode));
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
          ],
        ),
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
              minHitWidth: 44,
              minHitHeight: 44,
              onTap: () => onCycle!(-1),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Icon(CupertinoIcons.chevron_left, semanticLabel: '上一项', size: 14, color: color),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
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
              minHitWidth: 44,
              minHitHeight: 44,
              onTap: () => onCycle!(1),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Icon(CupertinoIcons.chevron_right, semanticLabel: '下一项', size: 14, color: color),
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
    required this.request,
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
  final PendingInteraction? request;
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
    final isDangerCmd = !isPhoneTool && approvalRequiresOneOff(widget.command);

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

    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final scrollCard = compactCard || largeText || widget.pendingCount > 1;
    Widget layout({required List<Widget> children}) {
      final content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      );
      // Switching from an edited answer can bring up approval while the
      // keyboard is still on screen. Never compress the scope or decisions.
      return scrollCard ? SingleChildScrollView(child: content) : content;
    }

    Widget preview({required Widget child}) => scrollCard ? child : Flexible(child: child);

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
          child: layout(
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
                ],
              ),
              if (widget.pendingCount > 1 || widget.onCollapse != null)
                Row(
                  children: [
                    if (widget.pendingCount > 1)
                      _TakeoverPendingSwitcher(
                        index: widget.pendingIndex,
                        count: widget.pendingCount,
                        color: badgeColor,
                        tintColor: badgeColor.withValues(alpha: t.isDark ? 0.20 : 0.12),
                        onCycle: widget.onCyclePending,
                      ),
                    const Spacer(),
                    if (widget.onCollapse != null)
                      Tooltip(
                        message: '收起查看对话',
                        child: GrassBagSpringTap(
                          minHitWidth: 44,
                          minHitHeight: 44,
                          onTap: widget.onCollapse!,
                          child: Icon(CupertinoIcons.chevron_down, size: 17, color: t.text2),
                        ),
                      ),
                  ],
                ),
              const SizedBox(height: 14),
              // Adaptive high-contrast command/action preview well (single crisp hairline border, zero double-rim!)
              if (!(_showDenyFeedback && compactCard))
                preview(
                  child: Container(
                    constraints: BoxConstraints(
                      maxHeight: math.max(112.0, math.min(260.0, widget.maxHeight * 0.48)),
                    ),
                    decoration: ShapeDecoration(
                      color: wellBg,
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(color: wellBorder, width: 0.8),
                      ),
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
                              if (widget.command.length > 140 || widget.command.contains('\n')) ...[
                                GrassBagSpringTap(
                                  onTap: () => showCommandOutputSheet(
                                    context,
                                    command: wellEyebrow,
                                    failed: isDangerCmd,
                                    outputText: widget.command,
                                  ),
                                  pressedScale: 0.92,
                                  enablePointerGlow: false,
                                  haptic: true,
                                  child: GrassBagFresnelGlassSurface(
                                    isPill: true,
                                    innerWell: true,
                                    interactive: true,
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          CupertinoIcons.arrow_up_left_arrow_down_right,
                                          size: 10.5,
                                          color: t.primary,
                                        ),
                                        const SizedBox(width: 3),
                                        Text(
                                          '全屏',
                                          style: TextStyle(
                                            fontSize: 11.0,
                                            fontWeight: FontWeight.w600,
                                            color: t.primary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                              ],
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
                                Flexible(
                                  child: Text(
                                    '本会话放行「${widget.approvablePrefix}」前缀',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.primary,
                                    ),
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
                                Flexible(
                                  child: Text(
                                    _showDenyFeedback ? '收起指导说明' : '拒绝并指导替代方案…',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: _showDenyFeedback ? t.err : t.text2,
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
              ] else
                ApprovalActions(
                  key: ObjectKey(widget.request),
                  request: widget.request,
                  target: widget.command,
                  tier: widget.tier,
                  highRisk: isDangerCmd,
                  busy: _decided,
                  onDecision: _handleTap,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget buildUserQuestionTakeoverForTest(ActiveUserQuestion question) =>
    _UserQuestionTakeoverCard(
      question: question,
      tier: GrassBagGlassTier.solid,
      maxHeight: 320,
      onSubmit: (_) async => true,
      onCancel: () async => true,
    );

class _UserQuestionTakeoverCard extends StatefulWidget {
  const _UserQuestionTakeoverCard({
    super.key,
    required this.question,
    this.deferred = false,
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
  final bool deferred;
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
  final Map<String, String> _stashedCustomById = {};
  final Map<String, FocusNode> _focusNodes = {};
  final Map<String, GlobalKey> _questionKeys = {};
  final List<TextEditingController> _pendingDisposeCtrls = [];
  final List<FocusNode> _pendingDisposeFocusNodes = [];
  bool _disposeScheduled = false;
  final ScrollController _scrollCtrl = ScrollController();

  GlobalKey _keyForQuestion(String id) =>
      _questionKeys.putIfAbsent(id, () => GlobalKey());
  final ValueNotifier<int> _answerVersion = ValueNotifier<int>(0);
  DateTime _mountedAt = DateTime.now();
  bool _submitting = false;

  void _hydrateInitialDraft() {
    final draft = widget.initialDraft;
    if (draft == null) return;
    for (final entry in draft.selected.entries) {
      _selectedById[entry.key] = Set<String>.of(entry.value);
    }
    for (final entry in draft.custom.entries) {
      if (entry.value.isNotEmpty) {
        _customCtrls[entry.key] = TextEditingController(text: entry.value);
      }
    }
  }

  void _disposePendingResources() {
    _disposeScheduled = false;
    for (final c in _pendingDisposeCtrls) {
      c.dispose();
    }
    _pendingDisposeCtrls.clear();
    for (final f in _pendingDisposeFocusNodes) {
      f.dispose();
    }
    _pendingDisposeFocusNodes.clear();
  }

  void _schedulePendingDisposal() {
    if (_disposeScheduled) return;
    _disposeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _disposePendingResources();
    });
  }

  @override
  void initState() {
    super.initState();
    _hydrateInitialDraft();
  }

  @override
  void didUpdateWidget(covariant _UserQuestionTakeoverCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.question.interactionId != widget.question.interactionId) {
      if (_customCtrls.isNotEmpty) {
        _pendingDisposeCtrls.addAll(_customCtrls.values);
        _customCtrls.clear();
      }
      if (_focusNodes.isNotEmpty) {
        for (final node in _focusNodes.values) {
          if (node.hasFocus) node.unfocus();
        }
        _pendingDisposeFocusNodes.addAll(_focusNodes.values);
        _focusNodes.clear();
      }
      if (_pendingDisposeCtrls.isNotEmpty || _pendingDisposeFocusNodes.isNotEmpty) {
        _schedulePendingDisposal();
      }
      _selectedById.clear();
      _stashedCustomById.clear();
      _questionKeys.clear();
      _submitting = false;
      _mountedAt = DateTime.now();
      _hydrateInitialDraft();
      _answerVersion.value++;
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(0.0);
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
    // A local collapse neither skips a question nor sends a response.
    if (!widget.deferred && DateTime.now().difference(_mountedAt).inMilliseconds < 260) {
      return;
    }
    final interactionId = widget.question.interactionId;
    setState(() => _submitting = true);
    final ok = await widget.onCancel();
    if (mounted && !ok && widget.question.interactionId == interactionId) {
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
    _disposePendingResources();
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

  bool get _canSubmit => _items.isNotEmpty && _unansweredCount == 0 && !_submitting &&
      _items.every((q) => (_selectedById[q.id] ?? const <String>{}).every(q.permitsSelection));

  Future<void> _confirm() async {
    if (!_canSubmit) return;
    final interactionId = widget.question.interactionId;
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
    if (mounted && !ok && widget.question.interactionId == interactionId) {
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
            14,
            compactCard ? 10 : 15,
            14,
            compactCard ? 10 : 15,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.pendingCount > 1 || widget.onCollapse != null) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (widget.pendingCount <= 1) const Spacer(),
                    if (widget.pendingCount > 1) ...[
                      _TakeoverPendingSwitcher(
                        index: widget.pendingIndex,
                        count: widget.pendingCount,
                        color: t.primary,
                        tintColor: t.primarySoft,
                        onCycle: widget.onCyclePending,
                      ),
                    ],
                    if (widget.onCollapse != null)
                      Tooltip(
                        message: '收起查看对话',
                        child: GrassBagSpringTap(
                          minHitWidth: 44,
                          minHitHeight: 44,
                          onTap: widget.onCollapse!,
                          child: Icon(CupertinoIcons.chevron_down, size: 17, color: t.text2),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
              ],
              Flexible(
                child: RepaintBoundary(
                  child: SingleChildScrollView(
                    controller: _scrollCtrl,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.question.subagentLabel?.trim().isNotEmpty == true) ...[
                    Text('来自子代理「${widget.question.subagentLabel}」',
                        style: TextStyle(fontSize: 12.5, color: t.text2)),
                    const SizedBox(height: 5),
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
                        key: q.isApproval && !q.reviewBindingMatches
                            ? ValueKey(qi)
                            : _keyForQuestion(q.id),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (q.title.trim().isNotEmpty && q.title != '需要你的确认' &&
                              q.prompt.isNotEmpty && q.title != q.prompt) ...[
                            Text(q.title, style: TextStyle(fontSize: 13, color: t.text2)),
                            const SizedBox(height: 4),
                          ],
                          Semantics(
                            header: true,
                            child: Text(
                              '${multiQ ? '${qi + 1}. ' : ''}${q.prompt.isNotEmpty ? q.prompt : q.title}${q.multiSelect ? '（可多选）' : ''}',
                              style: TextStyle(
                                fontSize: compactCard ? 15 : 16,
                                height: 1.4,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                          ),
                          if (q.isApproval && !q.hasReviewableScope) ...[
                            const SizedBox(height: 8),
                            Text(
                              q.reviewBindingMatches
                                  ? '未收到本次申请的具体范围，无法批准。请让助手重新提交。'
                                  : '申请信息不匹配，无法在这里处理。请到主机核对。',
                              style: TextStyle(fontSize: 14, height: 1.5, color: t.text),
                            ),
                          ] else if (q.isPlanReview) ...[
                            const SizedBox(height: 10),
                            if (q.hasReviewablePlan)
                              SelectableText(
                                q.detail!,
                                style: TextStyle(fontSize: 14, height: 1.5, color: t.text),
                              )
                            else
                              Text('没有收到本次计划的正文，无法批准。请让助手重新提交计划。',
                                  style: TextStyle(fontSize: 13, color: t.text2)),
                          ] else if (q.detail?.trim().isNotEmpty == true) ...[
                            const SizedBox(height: 8),
                            if (q.approvalSubject?.trim().isNotEmpty == true &&
                                !q.prompt.contains(q.approvalSubject!)) ...[
                              Text('申请对象：${q.approvalSubject}',
                                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text)),
                              const SizedBox(height: 4),
                            ],
                            // Plain text inside the question's own scroll flow.
                            // No URL fetches, markdown execution or clipped preview.
                            Text(q.detail!, style: TextStyle(fontSize: 14, height: 1.5, color: t.text)),
                          ],
                          const SizedBox(height: 10),
                          if (q.options.isNotEmpty)
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (var i = 0; i < q.options.length; i++)
                                  if (q.permitsSelection(q.options[i])) () {
                                    final opt = q.options[i];
                                    final desc = i < q.optionDescriptions.length
                                        ? q.optionDescriptions[i]
                                        : '';
                                    final picked = pickedSet.contains(opt);
                                    final chip = GrassBagSpringTap(
                                      minHitWidth: q.isApproval ? 48 : null,
                                      minHitHeight: q.isApproval ? 48 : null,
                                      enablePointerGlow: false,
                                      haptic: true,
                                      onTap: () {
                                        if (_submitting) return;
                                        setState(() {
                                          if (q.multiSelect) {
                                            if (!pickedSet.add(opt)) pickedSet.remove(opt);
                                          } else if (pickedSet.contains(opt)) {
                                            pickedSet.remove(opt);
                                            final stashed = _stashedCustomById.remove(q.id);
                                            if (stashed != null &&
                                                stashed.isNotEmpty &&
                                                ctrl.text.isEmpty) {
                                              ctrl.text = stashed;
                                            }
                                          } else {
                                            pickedSet
                                              ..clear()
                                              ..add(opt);
                                            // Stash custom text before clearing so unselecting the
                                            // chip restores the user's typed text losslessly!
                                            if (ctrl.text.isNotEmpty) {
                                              _stashedCustomById[q.id] = ctrl.text;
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
                                                Icon(
                                                  q.multiSelect
                                                      ? (picked
                                                          ? CupertinoIcons.checkmark_square_fill
                                                          : CupertinoIcons.square)
                                                      : (picked
                                                          ? CupertinoIcons.checkmark_circle_fill
                                                          : CupertinoIcons.circle),
                                                  size: 13.5,
                                                  color: picked ? t.primary : t.text3,
                                                ),
                                                const SizedBox(width: 5),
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
                                    return Semantics(
                                      button: true,
                                      selected: picked,
                                      child: chip,
                                    );
                                  }(),
                              ],
                            ),
                          if (q.acceptsFreeText) ...[
                            if (q.options.isNotEmpty) const SizedBox(height: 9),
                            GrassBagTextField(
                              controller: ctrl,
                              focusNode: _focusFor(q.id),
                              placeholder: q.options.isEmpty
                                  ? '请输入你的回答…'
                                  : (q.multiSelect
                                      ? '或输入其他补充说明…'
                                      : (pickedSet.isEmpty ? '或输入其他回答…' : '输入会替换已选答案…')),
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
                                  if (nextQ.acceptsFreeText) {
                                    _focusFor(nextQ.id).requestFocus();
                                  }
                                } else {
                                  // Finishing IME input is not consent to send.
                                  _focusFor(q.id).unfocus();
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
                label: widget.deferred ? '稍后回答' : '跳过',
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
                            ? (widget.deferred ? '作为新消息提交' :
                                (_customCtrls.values.any((c) => c.text.trim().isNotEmpty) ? '提交回答' : '提交选择'))
                            : (multiQ ? '还有 $_unansweredCount 题未回答' : '提交回答')),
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
                                    final qCtx = _questionKeys[item.id]?.currentContext;
                                    if (qCtx != null && qCtx.mounted) {
                                      Scrollable.ensureVisible(
                                        qCtx,
                                        duration: const Duration(milliseconds: 220),
                                        curve: Curves.easeOutCubic,
                                        alignment: 0.25,
                                      );
                                    }
                                    if (item.acceptsFreeText) {
                                      _focusFor(item.id).requestFocus();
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
          padding: const EdgeInsets.fromLTRB(14, 15, 14, 15),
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
        child: AnimatedSize(
          duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
          curve: Curves.easeOutCubic,
          alignment: Alignment.centerLeft,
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
              headerSubtitle: slice.isCompactingContext ? '正在精简上下文…' : null,
              preferAbove: true,
              menuWidth: 232.0,
              items: [
                GrassBagContextMenuItem(
                  label: '立即精简上下文',
                  icon: CupertinoIcons.arrow_down_right_arrow_up_left,
                  enabled: !slice.isCompactingContext,
                  accentColor: pctInt >= 85 ? t.err : (pctInt >= 65 ? t.warn : t.primary),
                  onTap: () => unawaited(ctrl.compactContext()),
                ),
                GrassBagContextMenuItem(
                  label: '创建分支对话 (Fork)',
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
              minHitWidth: _composerHitSize,
              minHitHeight: _composerHitSize,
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
        const SizedBox(width: 5),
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
          canReadGoalActivation: s.canReadGoalActivation,
          goalOwner: s.chatScope,
          goals: s.goals,
          todos: s.todos,
          glassTier: s.glassTier,
        ),
      ),
    );
    if (slice.isEmptyChat) return const SizedBox.shrink();
    final activeGoal = slice.goals.where((g) => !g.isCompleted).firstOrNull;
    final activeGoalNeedsRead = !slice.goalOwner.temporary && activeGoal?.isActivationUnknown == true;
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
                  canReadGoalActivation: st.canReadGoalActivation,
                  goalOwner: st.chatScope,
                  goals: st.goals,
                  todos: st.todos,
                  glassTier: st.glassTier,
                ),
              ),
            );
            final c = sheetRef.read(appProvider.notifier);
            final curGoal = s.goals.where((g) => !g.isCompleted).firstOrNull;
            final curGoalNeedsRead = !s.goalOwner.temporary && curGoal?.isActivationUnknown == true;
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
                      if (!curGoal.isDraft) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            if (!curGoalNeedsRead || s.canReadGoalActivation)
                              Expanded(
                                child: GrassBagSecondaryGlassButton(
                                  label: curGoalNeedsRead
                                      ? '刷新目标状态'
                                      : (curGoal.isArmed ? '暂停目标' : '恢复执行'),
                                  height: 36,
                                  tier: s.glassTier,
                                  insideGlass: true,
                                  accentForeground: !curGoal.isArmed,
                                  onTap: () {
                                    final status = curGoal.isArmed ? 'paused' : 'active';
                                    if (s.goalOwner.temporary) {
                                      c.updateGoalStatus(curGoal.id, status);
                                    } else if (curGoalNeedsRead) {
                                      c.refreshGoalActivation(s.goalOwner, curGoal);
                                    } else {
                                      c.updateOrdinaryGoalStatus(curGoal, status, owner: s.goalOwner);
                                    }
                                  },
                                ),
                              ),
                            if (!curGoalNeedsRead || s.canReadGoalActivation)
                              const SizedBox(width: 8),
                            Expanded(
                              child: GrassBagPrimaryGlassButton(
                                label: '标记达成',
                                height: 36,
                                tier: s.glassTier,
                                insideGlass: true,
                                onTap: () {
                                  if (s.goalOwner.temporary) {
                                    c.updateGoalStatus(curGoal.id, 'completed');
                                  } else {
                                    c.updateOrdinaryGoalStatus(curGoal, 'completed', owner: s.goalOwner);
                                  }
                                  Navigator.of(ctx).pop();
                                },
                              ),
                            ),
                          ],
                        ),
                      ],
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
        interactiveGlow: false,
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
            if (activeGoal != null && !activeGoal.isDraft &&
                (!activeGoalNeedsRead || slice.canReadGoalActivation)) ...[
              const SizedBox(width: 2),
              Tooltip(
                message: activeGoalNeedsRead
                    ? '刷新目标状态'
                    : (activeGoal.isArmed ? '暂停目标' : '继续目标'),
                excludeFromSemantics: true,
                child: Semantics(
                  button: true,
                  label: activeGoalNeedsRead
                      ? '刷新目标状态'
                      : (activeGoal.isArmed ? '暂停目标' : '继续目标'),
                  child: GrassBagSpringTap(
                    onTap: () {
                      final status = activeGoal.isArmed ? 'paused' : 'active';
                      if (slice.goalOwner.temporary) {
                        ctrl.updateGoalStatus(activeGoal.id, status);
                      } else if (activeGoalNeedsRead) {
                        ctrl.refreshGoalActivation(slice.goalOwner, activeGoal);
                      } else {
                        ctrl.updateOrdinaryGoalStatus(activeGoal, status, owner: slice.goalOwner);
                      }
                    },
                    pressedScale: 0.90,
                    haptic: true,
                    child: SizedBox(
                      width: 36,
                      height: 36,
                      child: Center(
                        child: Icon(
                          activeGoalNeedsRead
                              ? CupertinoIcons.arrow_clockwise
                              : (activeGoal.isArmed ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill),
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
        transitionBuilder: (w, anim) => AnimatedBuilder(
          animation: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.84, end: 1.0).animate(anim),
            child: w,
          ),
          builder: (_, scaledChild) => GrassBagControlledOpacity(
            opacity: anim.value,
            child: scaledChild,
          ),
        ),
        child: visible
            ? KeyedSubtree(key: const ValueKey('toolbar-slot-on'), child: child)
            : const SizedBox.shrink(key: ValueKey('toolbar-slot-off')),
      ),
    );
  }
}

class _ComposerOverlaySwitcher extends StatelessWidget {
  const _ComposerOverlaySwitcher({required this.tier, required this.child});

  static const _openDuration = Duration(milliseconds: 200);
  static const _closeDuration = Duration(milliseconds: 140);

  final GrassBagGlassTier tier;
  final Widget child;

  static Widget transition(
    Widget child,
    Animation<double> animation,
    GrassBagGlassTier tier,
  ) =>
      _ComposerSlideMaterialize(
        animation: animation,
        tier: tier,
        alignment: switch (child.key) {
          ValueKey(value: 'plus-deck-open') => Alignment.bottomLeft,
          ValueKey(value: 'stream-mode-deck-open') => Alignment.bottomRight,
          _ => Alignment.bottomCenter,
        },
        beginOffset: const Offset(0, 0.05),
        scaleFrom: 0.94,
        contentSigma: 0.0,
        child: child,
      );

  @override
  Widget build(BuildContext context) {
    if (_useAndroidPlusDeck) {
      return _AndroidComposerOverlaySlot(
        tier: tier,
        child: child.key == const ValueKey('composer-overlay-empty')
            ? null
            : child,
      );
    }
    return AnimatedSwitcher(
      duration: GrassBagMotion.duration(context, _openDuration),
      reverseDuration: GrassBagMotion.duration(context, _closeDuration),
      switchInCurve: Curves.linear,
      switchOutCurve: Curves.linear,
      layoutBuilder: (current, outgoing) => Stack(
        alignment: Alignment.bottomCenter,
        clipBehavior: Clip.none,
        children: [...outgoing, if (current != null) current],
      ),
      transitionBuilder: (child, animation) => transition(child, animation, tier),
      child: child,
    );
  }
}

class _AndroidComposerOverlaySlot extends StatefulWidget {
  const _AndroidComposerOverlaySlot({required this.tier, this.child});

  final GrassBagGlassTier tier;
  final Widget? child;

  @override
  State<_AndroidComposerOverlaySlot> createState() =>
      _AndroidComposerOverlaySlotState();
}

class _AndroidComposerOverlaySlotState extends State<_AndroidComposerOverlaySlot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress;
  Widget? _outgoing;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _progress = AnimationController(
      vsync: this,
      value: widget.child == null ? 0.0 : 1.0,
      duration: _ComposerOverlaySwitcher._openDuration,
      reverseDuration: _ComposerOverlaySwitcher._closeDuration,
    )..addStatusListener(_dropDismissedChild);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = GrassBagMotion.reduceMotion(context);
    if (_reduceMotion == next) return;
    _reduceMotion = next;
    if (next) _settleOrAnimate();
  }

  @override
  void didUpdateWidget(covariant _AndroidComposerOverlaySlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.child != null) {
      _outgoing = null;
    } else if (oldWidget.child != null) {
      _outgoing = oldWidget.child;
    }
    if ((oldWidget.child == null) != (widget.child == null)) {
      _settleOrAnimate();
    }
  }

  void _settleOrAnimate() {
    final open = widget.child != null;
    final target = open ? 1.0 : 0.0;
    if (_reduceMotion || _progress.value == target) {
      if (!open) _outgoing = null;
      _progress.value = target;
    } else if (open) {
      _progress.forward();
    } else {
      _progress.reverse();
    }
  }

  void _dropDismissedChild(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && _outgoing != null &&
        widget.child == null) {
      setState(() => _outgoing = null);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final plate = widget.child ?? _outgoing;
    if (plate == null) return const SizedBox.shrink();
    final exiting = widget.child == null;
    // Only the lens can finish its exit. An outgoing tool is no longer a
    // destination for taps, keyboard focus or accessibility actions.
    return ExcludeSemantics(
      excluding: exiting,
      child: ExcludeFocus(
        excluding: exiting,
        child: IgnorePointer(
          ignoring: exiting,
          child: _ComposerOverlaySwitcher.transition(plate, _progress, widget.tier),
        ),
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

class _ExpandedFormatChip extends StatelessWidget {
  const _ExpandedFormatChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.accent = false,
    this.enabled = true,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool accent;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = !enabled ? t.text3.withValues(alpha: 0.45) : (accent ? t.primary : t.text2);
    return GrassBagSpringTap(
      enabled: enabled && onTap != null,
      pressedScale: 0.93,
      enablePointerGlow: false,
      haptic: true,
      onTap: onTap ?? () {},
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        innerWell: true,
        tintColor: accent ? t.primarySoft : null,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: fg),
            const SizedBox(width: 4.5),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: accent ? FontWeight.w600 : FontWeight.w500,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FullscreenQuickReferenceSheetBody extends ConsumerStatefulWidget {
  const _FullscreenQuickReferenceSheetBody({
    required this.onToggleReference,
    required this.isReferenced,
    this.stillOwnsReference,
  });

  final ValueChanged<Map<String, String>> onToggleReference;
  final bool Function(String path) isReferenced;
  final bool Function()? stillOwnsReference;

  @override
  ConsumerState<_FullscreenQuickReferenceSheetBody> createState() =>
      _FullscreenQuickReferenceSheetBodyState();
}

class _FullscreenQuickReferenceSheetBodyState
    extends ConsumerState<_FullscreenQuickReferenceSheetBody> {
  final TextEditingController _queryCtrl = TextEditingController();
  String _query = '';
  int _pickedCount = 0;

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final snap = ref.watch(
      appProvider.select(
        (s) => (
          diffs: s.workspaceDiffs,
          files: s.workspaceFiles,
          sessions: s.sessions,
          activeSessionId: s.activeSessionId,
          isTemporaryChat: s.isTemporaryChat,
          tier: s.glassTier,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final seen = <String>{};
    final items = <({Map<String, String> item, int rank})>[];
    for (final d in snap.diffs) {
      final p = d.path.trim();
      if (p.isEmpty) continue;
      final r = ChatComposerDock.scoreMentionCandidate(_query, p, '');
      if (r >= 0 && seen.add(p)) {
        items.add((
          item: {'path': p, 'kind': 'file', 'badge': d.summary},
          rank: r,
        ));
      }
    }
    if (!snap.isTemporaryChat) {
      for (final p in ctrl.getCachedMentionFilePaths()) {
        final r = ChatComposerDock.scoreMentionCandidate(_query, p, '');
        if (r >= 0 && seen.add(p)) {
          items.add((item: {'path': p, 'kind': 'file'}, rank: r));
        }
      }
    }
    void walkNodes(List<WorkspaceFileNode> nodes) {
      for (final n in nodes) {
        if (!n.isDir) {
          final r = ChatComposerDock.scoreMentionCandidate(_query, n.path, '');
          if (r >= 0 && seen.add(n.path)) {
            items.add((item: {'path': n.path, 'kind': 'file'}, rank: r));
          }
        }
        if (n.children.isNotEmpty) walkNodes(n.children);
      }
    }
    walkNodes(snap.files);
    if (!snap.isTemporaryChat) {
      for (final s in snap.sessions) {
        if (s.archived || s.id == snap.activeSessionId) continue;
        final p = 'session:${s.id}';
        final r = ChatComposerDock.scoreMentionCandidate(_query, p, s.title);
        if (r >= 0 && seen.add(p)) {
          items.add((
            item: {'path': p, 'label': s.title, 'kind': 'session'},
            rank: r,
          ));
        }
      }
    }
    if (_query.trim().isNotEmpty) {
      items.sort((a, b) => a.rank.compareTo(b.rank));
    }
    final display = items.take(30).map((e) => e.item).toList(growable: false);
    final stillOwnsReference = widget.stillOwnsReference;
    final selectionRoute =
        stillOwnsReference == null ? null : ModalRoute.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _queryCtrl,
          autofocus: true,
          insideGlass: true,
          placeholder: snap.isTemporaryChat ? '搜索当前临时沙箱文件…' : '搜索工作区文件或历史会话…',
          prefix: Padding(
            padding: const EdgeInsets.only(left: 2, right: 6),
            child: Icon(CupertinoIcons.search, size: 14, color: t.text3),
          ),
          onChanged: (v) => setState(() => _query = v),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: display.isEmpty
              ? Center(
                  child: Text(
                    snap.isTemporaryChat ? '当前临时沙箱暂无可引用文件' : '未找到匹配的文件或历史会话',
                    style: TextStyle(fontSize: 13, color: t.text3),
                  ),
                )
              : ListView.separated(
                  physics: const BouncingScrollPhysics(),
                  itemCount: display.length,
                  separatorBuilder: (_, __) => Divider(height: 0.5, color: t.sep),
                  itemBuilder: (_, idx) {
                    final item = display[idx];
                    final path = item['path'] ?? '';
                    final isSess = item['kind'] == 'session';
                    final slash = path.lastIndexOf('/');
                    final title = isSess
                        ? (item['label'] ?? path)
                        : (slash >= 0 ? path.substring(slash + 1) : path);
                    final sub = isSess ? path : (slash > 0 ? path.substring(0, slash) : '');
                    final picked = widget.isReferenced(path);
                    return GrassBagSpringTap(
                      enablePointerGlow: false,
                      onTap: () {
                        if (stillOwnsReference != null &&
                            (selectionRoute?.isCurrent != true ||
                                !stillOwnsReference())) {
                          return;
                        }
                        HapticFeedback.selectionClick();
                        widget.onToggleReference(item);
                        setState(() {
                          if (!picked) {
                            _pickedCount++;
                          } else if (_pickedCount > 0) {
                            _pickedCount--;
                          }
                        });
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                        child: Row(
                          children: [
                            Icon(
                              isSess
                                  ? CupertinoIcons.chat_bubble_text_fill
                                  : previewFileIcon(path),
                              size: 15,
                              color: isSess ? t.dusk : t.primary,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: isSess ? null : 'monospace',
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: t.text,
                                    ),
                                  ),
                                  if (sub.isNotEmpty)
                                    Text(
                                      sub,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 11,
                                        color: t.text3,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Icon(
                              picked
                                  ? CupertinoIcons.checkmark_circle_fill
                                  : CupertinoIcons.plus_circle,
                              size: 18,
                              color: picked ? t.primary : t.text3,
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 10),
        GrassBagPrimaryGlassButton(
          label: _pickedCount > 0 ? '完成 ($_pickedCount)' : '完成',
          height: 40,
          tier: snap.tier,
          insideGlass: true,
          onTap: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

@visibleForTesting
bool debugComposerPlusOpenOf(State<ChatComposerDock> state) =>
    (state as _ChatComposerDockState)._plusOpen;

@visibleForTesting
bool debugComposerAwaitingEditAttachmentsOf(State<ChatComposerDock> state) =>
    (state as _ChatComposerDockState)._awaitingEditAttachments;

@visibleForTesting
void debugSetComposerTransientFlagsForTest(
  State<ChatComposerDock> state, {
  bool? plusOpen,
  bool? awaitingEditAttachments,
}) {
  final s = state as _ChatComposerDockState;
  if (plusOpen != null) {
    s._setPlusOpen(plusOpen);
  }
  if (awaitingEditAttachments != null) {
    s._awaitingEditAttachments = awaitingEditAttachments;
  }
}

@visibleForTesting
Widget buildUserQuestionTakeoverCardForTest({
  Key? key,
  required ActiveUserQuestion question,
  bool deferred = false,
  ({Map<String, Set<String>> selected, Map<String, String> custom})? initialDraft,
  ValueChanged<({Map<String, Set<String>> selected, Map<String, String> custom})>? onDraftChanged,
  double maxHeight = 420,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  required Future<bool> Function(Object) onSubmit,
  required Future<bool> Function() onCancel,
}) {
  return _UserQuestionTakeoverCard(
    key: key,
    question: question,
    deferred: deferred,
    initialDraft: initialDraft,
    onDraftChanged: onDraftChanged,
    maxHeight: maxHeight,
    tier: tier,
    onSubmit: onSubmit,
    onCancel: onCancel,
  );
}

@visibleForTesting
({
  Map<String, Set<String>> selectedById,
  Map<String, String> customTextById,
  Map<String, String> stashedCustomById,
  int pendingDisposeCtrlCount,
  int pendingDisposeFocusCount,
  bool submitting,
}) debugInspectUserQuestionCardState(State state) {
  final s = state as _UserQuestionTakeoverCardState;
  return (
    selectedById: {
      for (final e in s._selectedById.entries) e.key: Set<String>.of(e.value),
    },
    customTextById: {
      for (final e in s._customCtrls.entries) e.key: e.value.text,
    },
    stashedCustomById: Map<String, String>.of(s._stashedCustomById),
    pendingDisposeCtrlCount: s._pendingDisposeCtrls.length,
    pendingDisposeFocusCount: s._pendingDisposeFocusNodes.length,
    submitting: s._submitting,
  );
}
