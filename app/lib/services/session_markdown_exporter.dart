import 'dart:math' as math;

import 'package:gbridge_client/gbridge_client.dart';

/// Delivery policy enforced by [SessionMarkdownExporter].
enum SessionExportDeliveryMode {
  /// Strictly in-memory clipboard copy. Disk writes and history caches are forbidden.
  clipboardOnly,

  /// Standard session: may copy to clipboard or persist/share as a `.md` file.
  fileOrClipboard,
}

/// Thrown when code attempts to persist or cache a temporary-chat export to disk.
class TemporaryChatExportGuardException implements Exception {
  const TemporaryChatExportGuardException([
    this.message = '临时聊天禁止落盘写文件或写入历史缓存，仅允许纯内存生成并复制到剪贴板。',
  ]);

  final String message;

  @override
  String toString() => 'TemporaryChatExportGuardException: $message';
}

/// Lightweight immutable file-change entry rendered into the GFM summary table.
class SessionExportFileChange {
  const SessionExportFileChange({
    required this.path,
    this.added = 0,
    this.removed = 0,
    this.previousPath,
    this.summary,
    this.binary = false,
    this.untracked = false,
  });

  final String path;
  final int added;
  final int removed;
  final String? previousPath;
  final String? summary;
  final bool binary;
  final bool untracked;
}

/// Options controlling how a session is rendered into GitHub Flavored Markdown.
class SessionMarkdownExportOptions {
  const SessionMarkdownExportOptions({
    this.includeThinking = false,
    this.includeTools = true,
    this.includeFileChanges = true,
    this.includeUsage = true,
    this.isTemporaryChat = false,
    this.maxToolSummaryChars = 400,
    this.hasUnloadedHistory = false,
  });

  /// When true, folds chain-of-thought reasoning blocks into `<details><summary>思考过程</summary>...</details>`.
  final bool includeThinking;

  /// When true, renders concise tool call summaries with truncated safe code blocks.
  final bool includeTools;

  /// When true, appends a GFM file-changes summary table when file changes are provided.
  final bool includeFileChanges;

  /// When true, appends compact per-turn token usage metadata.
  final bool includeUsage;

  /// Temporary chat zero-disk-persistence guard.
  /// When true, [SessionMarkdownExportResult.allowDiskWrite] and
  /// [SessionMarkdownExportResult.allowHistoryCache] are strictly `false`.
  final bool isTemporaryChat;

  /// Maximum character length for a single tool summary before truncation.
  final int maxToolSummaryChars;

  /// Whether older turns have not yet been loaded into the client.
  final bool hasUnloadedHistory;
}

/// Result of exporting a session to GitHub Flavored Markdown.
class SessionMarkdownExportResult {
  const SessionMarkdownExportResult({
    required this.markdown,
    required this.isTemporaryChat,
    required this.allowDiskWrite,
    required this.allowHistoryCache,
    required this.deliveryMode,
    required this.suggestedFilename,
    required this.turnCount,
    required this.isEmpty,
    this.privacyNotice,
  });

  final String markdown;
  final bool isTemporaryChat;
  final bool allowDiskWrite;
  final bool allowHistoryCache;
  final SessionExportDeliveryMode deliveryMode;
  final String? suggestedFilename;
  final int turnCount;
  final bool isEmpty;
  final String? privacyNotice;

  /// Guardrail that callers must check before any file write, share-sheet temp file,
  /// or local history cache persistence.
  void assertDiskWriteAllowed() {
    if (isTemporaryChat || !allowDiskWrite || !allowHistoryCache) {
      throw const TemporaryChatExportGuardException();
    }
  }
}

/// Pure, deterministic GitHub Flavored Markdown (GFM) exporter for GrassBag sessions.
///
/// Contains zero Flutter UI or filesystem dependencies so temporary-chat exports
/// can never accidentally touch disk or persistent caches.
abstract final class SessionMarkdownExporter {
  static const String temporaryChatPrivacyNotice =
      '临时聊天隐私守卫：此内容仅在内存中生成并复制到剪贴板，未写入任何本地文件或历史缓存。';

  static final RegExp _backtickRunRe = RegExp(r'`+');
  static final RegExp _openingFenceRe = RegExp(r'^[ ]{0,3}(`{3,}|~{3,})');
  static final RegExp _detailsCloseRe = RegExp(r'</\s*details\s*>', caseSensitive: false);
  static final RegExp _unsafeFilenameRe = RegExp(r'[^\w\u4e00-\u9fa5-]+');
  static final RegExp _multiUnderscoreRe = RegExp(r'_+');
  static final RegExp _langSanitizeRe = RegExp(r'[^a-zA-Z0-9_+#.-]');

  /// Throws [TemporaryChatExportGuardException] if disk persistence is requested
  /// for a temporary chat.
  static void assertDiskWriteAllowed({required bool isTemporaryChat}) {
    if (isTemporaryChat) {
      throw const TemporaryChatExportGuardException();
    }
  }

  /// Computes a backtick fence strictly longer than any contiguous backtick run in [content].
  ///
  /// Guarantees at least [minLength] (default 3) backticks, so content containing
  /// triple backticks (` ``` `) automatically gets a quadruple fence (` ```` `), etc.
  static String safeCodeFence(String content, {int minLength = 3}) {
    var maxRun = 0;
    for (final match in _backtickRunRe.allMatches(content)) {
      final len = match.end - match.start;
      if (len > maxRun) {
        maxRun = len;
      }
    }
    final fenceLen = math.max(minLength, maxRun + 1);
    return '`' * fenceLen;
  }

  /// Wraps [content] in a dynamically sized fenced code block that cannot be broken
  /// by backticks inside [content].
  static String wrapCodeBlock(String content, {String language = ''}) {
    final normalized = _normalizeNewlines(content);
    final body = normalized.endsWith('\n')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    final fence = safeCodeFence(body);
    final cleanLang = language.replaceAll(_langSanitizeRe, '');
    if (body.isEmpty) {
      return '$fence$cleanLang\n$fence';
    }
    return '$fence$cleanLang\n$body\n$fence';
  }

  /// Safely wraps [content] as an inline code span, picking a delimiter longer than
  /// any backtick run inside [content].
  static String safeInlineCode(String content) {
    final singleLine = _normalizeNewlines(content).replaceAll('\n', ' ');
    var maxRun = 0;
    for (final match in _backtickRunRe.allMatches(singleLine)) {
      final len = match.end - match.start;
      if (len > maxRun) {
        maxRun = len;
      }
    }
    final delim = '`' * (maxRun + 1);
    final needsPad = singleLine.isNotEmpty &&
        (singleLine.startsWith('`') ||
            singleLine.endsWith('`') ||
            (singleLine.startsWith(' ') && singleLine.endsWith(' ') && singleLine.trim().isNotEmpty));
    return needsPad ? '$delim $singleLine $delim' : '$delim$singleLine$delim';
  }

  /// Ensures any unclosed fenced code block inside [markdown] is closed before the
  /// section ends, preventing malformed or interrupted turns from swallowing later turns.
  static String balanceCodeFences(String markdown) {
    final normalized = _normalizeNewlines(markdown);
    if (normalized.isEmpty) return normalized;

    String? openChar;
    var openLen = 0;

    for (final line in normalized.split('\n')) {
      if (openChar == null) {
        final match = _openingFenceRe.firstMatch(line);
        if (match != null) {
          final fence = match.group(1)!;
          final ch = fence[0];
          final rest = line.substring(match.end);
          // Per CommonMark, backtick info strings cannot contain backticks.
          if (ch == '`' && rest.contains('`')) {
            continue;
          }
          openChar = ch;
          openLen = fence.length;
        }
      } else {
        final trimmed = line.trimLeft();
        final leadingSpaces = line.length - trimmed.length;
        if (leadingSpaces <= 3 && trimmed.startsWith(openChar * openLen)) {
          var i = 0;
          while (i < trimmed.length && trimmed[i] == openChar) {
            i++;
          }
          if (i >= openLen && trimmed.substring(i).trim().isEmpty) {
            openChar = null;
            openLen = 0;
          }
        }
      }
    }

    if (openChar == null) {
      return normalized;
    }
    final closingFence = openChar * openLen;
    final suffix = normalized.endsWith('\n') ? closingFence : '\n$closingFence';
    return '$normalized$suffix';
  }

  /// Escapes `</details>` tags so reasoning content cannot break out of `<details>`.
  static String escapeDetailsClose(String content) {
    return content.replaceAll(_detailsCloseRe, '&lt;/details&gt;');
  }

  /// Truncates overly long text (e.g. verbose tool outputs) cleanly without splitting
  /// UTF-16 surrogate pairs.
  static String truncateText(String text, int maxChars) {
    final limit = math.max(32, maxChars);
    final normalized = _normalizeNewlines(text).trimRight();
    if (normalized.length <= limit) {
      return normalized;
    }
    var cut = limit;
    if (cut > 0 && cut < normalized.length) {
      final prevUnit = normalized.codeUnitAt(cut - 1);
      // Avoid splitting a UTF-16 high surrogate from its low surrogate.
      if (prevUnit >= 0xD800 && prevUnit <= 0xDBFF) {
        cut--;
      }
    }
    final head = normalized.substring(0, cut).trimRight();
    return '$head\n…（已截断，原文共 ${normalized.length} 字符）';
  }

  /// Generates a safe `.md` filename for persistent (non-temporary) sessions.
  static String sanitizeFilename(String title) {
    final base = title
        .trim()
        .replaceAll(_unsafeFilenameRe, '_')
        .replaceAll(_multiUnderscoreRe, '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final clipped = base.length > 64 ? base.substring(0, 64) : base;
    return '${clipped.isEmpty ? 'session' : clipped}.md';
  }

  /// Renders a session and its [turns] into deterministic GitHub Flavored Markdown.
  static SessionMarkdownExportResult export({
    required String title,
    required List<NormalizedTurn> turns,
    SessionMarkdownExportOptions options = const SessionMarkdownExportOptions(),
    DateTime? exportedAt,
    String? sessionId,
    String? workspaceName,
    String? modelName,
    List<SessionExportFileChange> fileChanges = const [],
  }) {
    final isTemp = options.isTemporaryChat;
    final resolvedTitle = _sanitizeHeadingText(
      title.trim().isEmpty ? (isTemp ? '临时聊天' : '未命名对话') : title.trim(),
    );
    final timestamp = exportedAt ?? DateTime.now();

    final buf = StringBuffer();
    buf.writeln('# $resolvedTitle');
    buf.writeln();

    if (isTemp) {
      buf.writeln('> **隐私守卫**：$temporaryChatPrivacyNotice');
      buf.writeln();
    }

    // Metadata block
    buf.writeln('- **导出时间**：${_formatTimestamp(timestamp)}');
    buf.writeln(
      '- **会话模式**：${isTemp ? '临时聊天（仅内存复制，不保存文件）' : '普通会话'}',
    );
    if (!isTemp && workspaceName != null && workspaceName.trim().isNotEmpty) {
      buf.writeln('- **工作区**：${_escapeInlineMeta(workspaceName.trim())}');
    }
    if (modelName != null && modelName.trim().isNotEmpty) {
      buf.writeln('- **模型**：${safeInlineCode(modelName.trim())}');
    }
    if (!isTemp &&
        sessionId != null &&
        sessionId.trim().isNotEmpty &&
        !sessionId.startsWith('pending-session-')) {
      buf.writeln('- **会话 ID**：${safeInlineCode(sessionId.trim())}');
    }
    buf.writeln('- **对话轮次**：${turns.length} 轮');

    if (options.hasUnloadedHistory) {
      buf.writeln();
      buf.writeln('> 注：当前仅导出客户端已加载的最近 ${turns.length} 轮对话，更早历史尚未加载。');
    }

    if (turns.isEmpty) {
      buf.writeln();
      buf.writeln('_当前会话暂无对话内容。_');
    } else {
      for (var i = 0; i < turns.length; i++) {
        _writeTurn(
          buf,
          turn: turns[i],
          index: i + 1,
          options: options,
          useUtc: timestamp.isUtc,
        );
      }
    }

    if (options.includeFileChanges && fileChanges.isNotEmpty) {
      _writeFileChangesSection(buf, fileChanges);
    }

    final markdown = '${buf.toString().trimRight()}\n';

    return SessionMarkdownExportResult(
      markdown: markdown,
      isTemporaryChat: isTemp,
      allowDiskWrite: !isTemp,
      allowHistoryCache: !isTemp,
      deliveryMode: isTemp
          ? SessionExportDeliveryMode.clipboardOnly
          : SessionExportDeliveryMode.fileOrClipboard,
      suggestedFilename: isTemp ? null : sanitizeFilename(resolvedTitle),
      turnCount: turns.length,
      isEmpty: turns.isEmpty,
      privacyNotice: isTemp ? temporaryChatPrivacyNotice : null,
    );
  }

  static void _writeTurn(
    StringBuffer buf, {
    required NormalizedTurn turn,
    required int index,
    required SessionMarkdownExportOptions options,
    required bool useUtc,
  }) {
    buf.writeln();
    buf.writeln('---');
    buf.writeln();

    final headingTags = <String>[];
    if (turn.isSteer) {
      headingTags.add('插话');
    }
    final statusBadge = _turnStatusLabel(turn.status);
    if (statusBadge != null) {
      headingTags.add(statusBadge);
    }
    final createdAtMs = turn.userMessage?.createdAt;
    if (createdAtMs != null && createdAtMs > 0) {
      final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs, isUtc: useUtc);
      headingTags.add(_formatTimestamp(dt));
    }

    final headingSuffix = headingTags.isEmpty ? '' : '（${headingTags.join(' · ')}）';
    buf.writeln('## 第 $index 轮$headingSuffix');

    // User message
    final userMsg = turn.userMessage;
    if (userMsg != null) {
      final userText = _normalizeNewlines(userMsg.text).trim();
      final hasAttachments = userMsg.attachments.isNotEmpty;
      final hasReferences = userMsg.references.isNotEmpty;
      if (userText.isNotEmpty || hasAttachments || hasReferences) {
        buf.writeln();
        buf.writeln('### 用户');
        if (userText.isNotEmpty) {
          buf.writeln();
          buf.writeln(balanceCodeFences(userText));
        }
        if (hasAttachments) {
          final names = userMsg.attachments
              .map((a) => (a['name'] ?? a['filename'] ?? a['id'] ?? '附件').toString().trim())
              .where((s) => s.isNotEmpty)
              .map(safeInlineCode)
              .toList(growable: false);
          if (names.isNotEmpty) {
            buf.writeln();
            buf.writeln('> 附件：${names.join('、')}');
          }
        }
        if (hasReferences) {
          final refs = userMsg.references
              .map((r) => (r['path'] ?? r['label'] ?? r['name'] ?? '').toString().trim())
              .where((s) => s.isNotEmpty)
              .map(safeInlineCode)
              .toList(growable: false);
          if (refs.isNotEmpty) {
            buf.writeln();
            buf.writeln('> 引用：${refs.join('、')}');
          }
        }
      }
    }

    // Assistant parts
    final thinkingSteps = options.includeThinking
        ? turn.steps
            .whereType<ReasoningStep>()
            .where((s) => !s.isIntermediateProse && s.text.trim().isNotEmpty)
            .toList(growable: false)
        : const <ReasoningStep>[];
    final toolSteps = options.includeTools
        ? turn.steps.whereType<ToolStep>().toList(growable: false)
        : const <ToolStep>[];
    final noticeSteps = turn.steps
        .whereType<NoticeStep>()
        .where((s) => s.text.trim().isNotEmpty)
        .toList(growable: false);
    final prose = _normalizeNewlines(turn.combinedAssistantProse).trim();
    final errMsg = turn.errorMessage?.trim() ?? '';
    final hasAssistantContent = thinkingSteps.isNotEmpty ||
        toolSteps.isNotEmpty ||
        noticeSteps.isNotEmpty ||
        prose.isNotEmpty ||
        turn.deliverables.isNotEmpty ||
        errMsg.isNotEmpty ||
        (options.includeUsage && turn.usage != null);

    if (!hasAssistantContent) {
      return;
    }

    buf.writeln();
    buf.writeln('### 助手');

    if (thinkingSteps.isNotEmpty) {
      final combinedThinking = thinkingSteps
          .map((s) => _normalizeNewlines(s.text).trim())
          .where((s) => s.isNotEmpty)
          .join('\n\n');
      if (combinedThinking.isNotEmpty) {
        final safeThinking = balanceCodeFences(escapeDetailsClose(combinedThinking));
        buf.writeln();
        buf.writeln('<details>');
        buf.writeln('<summary>思考过程</summary>');
        buf.writeln();
        buf.writeln(safeThinking);
        buf.writeln();
        buf.writeln('</details>');
      }
    }

    if (toolSteps.isNotEmpty) {
      buf.writeln();
      buf.writeln('#### 工具调用');
      for (final step in toolSteps) {
        final statusLabel = _toolStatusLabel(step.status);
        final title = _escapeInlineMeta(
          step.title.trim().isEmpty ? step.name : step.title.trim(),
        );
        final durationPart = step.durationMs != null && step.durationMs! >= 0
            ? ' · ${_formatDuration(step.durationMs!)}'
            : '';
        buf.writeln();
        buf.writeln('- **$title** (${safeInlineCode(step.name)}) · 状态：$statusLabel$durationPart');
        final rawSummary = _normalizeNewlines(step.summary).trim();
        if (rawSummary.isNotEmpty) {
          final truncated = truncateText(rawSummary, options.maxToolSummaryChars);
          buf.writeln();
          buf.writeln(wrapCodeBlock(truncated, language: 'text'));
        }
      }
    }

    for (final notice in noticeSteps) {
      final levelLabel = switch (notice.level) {
        'error' => '错误提示',
        'warn' || 'warning' => '警告',
        _ => '提示',
      };
      final text = _normalizeNewlines(notice.text).trim().replaceAll('\n', '\n> ');
      buf.writeln();
      buf.writeln('> **$levelLabel**：$text');
    }

    if (prose.isNotEmpty) {
      buf.writeln();
      buf.writeln(balanceCodeFences(prose));
    }

    if (turn.deliverables.isNotEmpty) {
      final items = <String>[];
      for (final item in turn.deliverables) {
        final path = (item['path'] ?? item['filePath'] ?? item['title'] ?? item['name'] ?? '')
            .toString()
            .trim();
        if (path.isNotEmpty) {
          final label = item['summary']?.toString().trim();
          items.add(
            label != null && label.isNotEmpty
                ? '- ${safeInlineCode(path)}：${_escapeInlineMeta(label)}'
                : '- ${safeInlineCode(path)}',
          );
        }
      }
      if (items.isNotEmpty) {
        buf.writeln();
        buf.writeln('#### 产出文件');
        buf.writeln();
        for (final line in items) {
          buf.writeln(line);
        }
      }
    }

    if (errMsg.isNotEmpty) {
      final codePrefix = (turn.errorCode != null && turn.errorCode!.trim().isNotEmpty)
          ? '${safeInlineCode(turn.errorCode!.trim())} '
          : '';
      buf.writeln();
      buf.writeln('> **错误**：$codePrefix${errMsg.replaceAll('\n', '\n> ')}');
    }

    if (options.includeUsage && turn.usage != null) {
      final u = turn.usage!;
      final parts = <String>[
        '输入 ${u.inputTokens} tokens',
        '输出 ${u.outputTokens} tokens',
        if (u.cacheReadTokens != null && u.cacheReadTokens! > 0)
          '缓存命中 ${u.cacheReadTokens} tokens',
        if (u.durationMs != null && u.durationMs! >= 0) '耗时 ${_formatDuration(u.durationMs!)}',
      ];
      buf.writeln();
      buf.writeln('_用量：${parts.join(' · ')}_');
    }
  }

  static void _writeFileChangesSection(
    StringBuffer buf,
    List<SessionExportFileChange> changes,
  ) {
    buf.writeln();
    buf.writeln('---');
    buf.writeln();
    buf.writeln('## 文件变更摘要');
    buf.writeln();
    buf.writeln('| 文件 | 变更 | 说明 |');
    buf.writeln('| --- | --- | --- |');
    for (final change in changes) {
      final displayPath = (change.previousPath != null && change.previousPath!.trim().isNotEmpty)
          ? '${safeInlineCode(change.previousPath!.trim())} -> ${safeInlineCode(change.path)}'
          : safeInlineCode(change.path);
      final stat = change.binary
          ? '二进制文件'
          : (change.untracked && change.added == 0 && change.removed == 0
              ? '新增文件'
              : '+${change.added} / -${change.removed}');
      final summary = (change.summary != null && change.summary!.trim().isNotEmpty)
          ? _escapeTableCell(change.summary!.trim())
          : (change.untracked ? '未跟踪新增' : '已修改');
      buf.writeln('| ${_escapeTableCell(displayPath)} | $stat | $summary |');
    }
  }

  static String _normalizeNewlines(String input) {
    return input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  }

  static String _sanitizeHeadingText(String text) {
    return _normalizeNewlines(text).replaceAll('\n', ' ').trim();
  }

  static String _escapeInlineMeta(String text) {
    return _normalizeNewlines(text).replaceAll('\n', ' ').trim();
  }

  static String _escapeTableCell(String text) {
    return _normalizeNewlines(text).replaceAll('\n', ' ').replaceAll('|', r'\|');
  }

  static String _formatTimestamp(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    final base =
        '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
    return dt.isUtc ? '$base UTC' : base;
  }

  static String _formatDuration(int durationMs) {
    if (durationMs < 1000) {
      return '${durationMs}ms';
    }
    final seconds = durationMs / 1000.0;
    return '${seconds.toStringAsFixed(seconds >= 10 ? 1 : 2)}s';
  }

  static String? _turnStatusLabel(String status) {
    return switch (status) {
      'streaming' => '生成中',
      'cancelled' => '已取消',
      'error' => '出错',
      _ => null,
    };
  }

  static String _toolStatusLabel(String status) {
    return switch (status) {
      'ok' => '成功',
      'error' => '失败',
      'running' => '进行中',
      _ => status.isEmpty ? '未知' : status,
    };
  }
}
