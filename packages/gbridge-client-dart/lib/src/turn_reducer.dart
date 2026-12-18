import 'models.dart';

/// Deterministic reducer folding real-time `/gbridge/v1/stream` session events
/// into immutable [NormalizedTurn] lists for smooth 120Hz Flutter rendering.
class TurnStreamReducer {
  TurnStreamReducer([List<NormalizedTurn> initial = const []])
      : _turns = List<NormalizedTurn>.of(initial);

  final List<NormalizedTurn> _turns;
  // Older bridges may classify a resumed user/message as a steer. Preserve
  // the original bubble and route later deltas addressed to the false ID.
  final _replayAliases = <String, String>{};

  // DSH also puts an immediate prompt through next-turn before claiming it.
  // A queue row is a second representation, not a second delivery, only when
  // the host echoes the exact request ID of our visible, non-queued prompt.
  // Keep just the two opaque identities for old bridges that lose turn/start
  // on a snapshot. Never correlate by body, timestamp or array position.
  ({String stableKey, String messageId})? _openingClaim;

  List<NormalizedTurn>? _cachedTurns;

  // Amortized O(1) StringBuffer accumulators for hot streaming assistant text & reasoning deltas
  // kept alive across read-only `turns` flushes so 1,000+ WS chunks never perform O(L^2) copies!
  StringBuffer? _activeTextBuf;
  int _activeTextTurnIdx = -1;
  int _activeTextMaxSeq = 0;
  bool _activeTextDirty = false;

  StringBuffer? _activeReasonBuf;
  int _activeReasonTurnIdx = -1;
  int _activeReasonStepIdx = -1;
  int _activeReasonMaxSeq = 0;
  bool _activeReasonDirty = false;

  // Amortized O(1) StringBuffer accumulators for streaming tool step outputs
  // materialized on demand when `turns` is read or a step/turn settles (eliminates O(L^2) copies).
  final Map<String, StringBuffer> _activeToolOutputBufs = <String, StringBuffer>{};
  final Map<String, ({int turnIdx, int stepIdx, int maxSeq})> _activeToolOutputMeta =
      <String, ({int turnIdx, int stepIdx, int maxSeq})>{};
  final Set<String> _dirtyToolOutputCallIds = <String>{};

  // Monotonic wall-clock start times for live reasoning & tool steps so we can
  // stamp accurate `durationMs` when transitioning to tools/answer/completion.
  final Map<String, int> _reasoningStartedAtMs = <String, int>{};
  final Map<String, int> _toolStartedAtMs = <String, int>{};
  String? _uncommittedReasoningId;

  /// Zero-flush O(1) check for whether the tail streaming turn already has buffered
  /// or committed assistant text or steps (avoids triggering full `turns` flush per WS delta!).
  bool get activeTurnHasOutput {
    if (_turns.isEmpty) return false;
    final lastIdx = _turns.length - 1;
    final last = _turns[lastIdx];
    if (!last.isStreaming) return false;
    if (last.assistantText.isNotEmpty || last.steps.isNotEmpty) return true;
    if (_activeTextBuf != null && _activeTextTurnIdx == lastIdx && _activeTextBuf!.isNotEmpty) {
      return true;
    }
    if (_activeReasonBuf != null && _activeReasonTurnIdx == lastIdx && _activeReasonBuf!.isNotEmpty) {
      return true;
    }
    if (_activeToolOutputBufs.isNotEmpty) {
      for (final entry in _activeToolOutputMeta.entries) {
        if (entry.value.turnIdx == lastIdx &&
            (_activeToolOutputBufs[entry.key]?.isNotEmpty ?? false)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Zero-flush O(1) check matching `_turns.isNotEmpty && _turns.last.isStreaming && !activeTurnHasOutput`.
  bool get isActiveTurnEmpty =>
      _turns.isNotEmpty && _turns.last.isStreaming && !activeTurnHasOutput;

  List<NormalizedTurn> get turns {
    _flushBuffers(detach: false);
    return _cachedTurns ??= List.unmodifiable(_turns);
  }

  void _invalidateCache() {
    _cachedTurns = null;
  }

  void _flushTextBuffer({bool detach = true}) {
    final buf = _activeTextBuf;
    final idx = _activeTextTurnIdx;
    final maxSeq = _activeTextMaxSeq;
    final dirty = _activeTextDirty;
    if (detach) {
      _activeTextBuf = null;
      _activeTextTurnIdx = -1;
      _activeTextMaxSeq = 0;
    }
    _activeTextDirty = false;
    if (!dirty || buf == null || idx < 0 || idx >= _turns.length) return;
    final cur = _turns[idx];
    _turns[idx] = cur.copyWith(
      status: 'streaming',
      seqEnd: maxSeq > cur.seqEnd ? maxSeq : cur.seqEnd,
      assistantText: buf.toString(),
    );
    _cachedTurns = null;
  }

  void _flushReasonBuffer({bool detach = true}) {
    final buf = _activeReasonBuf;
    final tIdx = _activeReasonTurnIdx;
    final sIdx = _activeReasonStepIdx;
    final maxSeq = _activeReasonMaxSeq;
    final dirty = _activeReasonDirty;
    if (detach) {
      _activeReasonBuf = null;
      _activeReasonTurnIdx = -1;
      _activeReasonStepIdx = -1;
      _activeReasonMaxSeq = 0;
    }
    _activeReasonDirty = false;
    if (!dirty || buf == null || tIdx < 0 || tIdx >= _turns.length) return;
    final cur = _turns[tIdx];
    if (sIdx < 0 || sIdx >= cur.steps.length || cur.steps[sIdx] is! ReasoningStep) return;
    final steps = List<NormalizedStep>.of(cur.steps);
    final prev = steps[sIdx] as ReasoningStep;
    final merged = buf.toString();
    final nextPreview = _needsPreviewUpdate(prev.text, prev.collapsedPreview)
        ? _previewLine(merged)
        : prev.collapsedPreview;
    steps[sIdx] = prev.copyWith(
      text: merged,
      collapsedPreview: nextPreview,
    );
    _turns[tIdx] = cur.copyWith(
      status: 'streaming',
      seqEnd: maxSeq > cur.seqEnd ? maxSeq : cur.seqEnd,
      steps: List.unmodifiable(steps),
    );
    _cachedTurns = null;
  }

  void _flushToolOutputBuffers({bool detach = true}) {
    if (_dirtyToolOutputCallIds.isNotEmpty) {
      final byTurn = <int, List<String>>{};
      for (final callId in _dirtyToolOutputCallIds) {
        final meta = _activeToolOutputMeta[callId];
        if (meta == null || meta.turnIdx < 0 || meta.turnIdx >= _turns.length) continue;
        byTurn.putIfAbsent(meta.turnIdx, () => <String>[]).add(callId);
      }
      _dirtyToolOutputCallIds.clear();
      for (final entry in byTurn.entries) {
        final tIdx = entry.key;
        final cur = _turns[tIdx];
        List<NormalizedStep>? steps;
        var nextSeqEnd = cur.seqEnd;
        for (final callId in entry.value) {
          final buf = _activeToolOutputBufs[callId];
          final meta = _activeToolOutputMeta[callId];
          if (buf == null || meta == null) continue;
          final currentSteps = steps ?? cur.steps;
          var sIdx = meta.stepIdx;
          if (sIdx < 0 ||
              sIdx >= currentSteps.length ||
              currentSteps[sIdx] is! ToolStep ||
              (currentSteps[sIdx] as ToolStep).callId != callId) {
            sIdx = currentSteps.indexWhere((s) => s is ToolStep && s.callId == callId);
          }
          if (sIdx < 0) continue;
          steps ??= List<NormalizedStep>.of(cur.steps);
          final prev = steps[sIdx] as ToolStep;
          final materialized = buf.toString();
          steps[sIdx] = prev.copyWith(
            summary: materialized,
            hasFullOutput: prev.hasFullOutput || materialized.isNotEmpty,
          );
          if (meta.maxSeq > nextSeqEnd) nextSeqEnd = meta.maxSeq;
          if (!detach && sIdx != meta.stepIdx) {
            _activeToolOutputMeta[callId] = (turnIdx: tIdx, stepIdx: sIdx, maxSeq: meta.maxSeq);
          }
        }
        if (steps != null) {
          _turns[tIdx] = cur.copyWith(
            status: cur.isStreaming ? 'streaming' : cur.status,
            seqEnd: nextSeqEnd,
            steps: List.unmodifiable(steps),
          );
          _cachedTurns = null;
        }
      }
    }
    if (detach) {
      _activeToolOutputBufs.clear();
      _activeToolOutputMeta.clear();
      _dirtyToolOutputCallIds.clear();
    }
  }

  void _flushBuffers({bool detach = true}) {
    if (_activeTextBuf != null) _flushTextBuffer(detach: detach);
    if (_activeReasonBuf != null) _flushReasonBuffer(detach: detach);
    if (_activeToolOutputBufs.isNotEmpty) _flushToolOutputBuffers(detach: detach);
  }

  String _resolveFallbackRunningToolCallId(int idx, int fallbackIdSeq) {
    if (idx >= 0 && idx < _turns.length) {
      final steps = _turns[idx].steps;
      for (var i = steps.length - 1; i >= 0; i--) {
        final s = steps[i];
        if (s is ToolStep && s.status == 'running') {
          return s.callId;
        }
      }
    }
    return 'call-$fallbackIdSeq';
  }

  void _appendToolOutput(int idx, String callId, String name, String delta, int eventSeq) {
    if (_activeTextBuf != null) _flushTextBuffer(detach: true);
    if (_activeReasonBuf != null) _flushReasonBuffer(detach: true);
    final existingBuf = _activeToolOutputBufs[callId];
    final existingMeta = _activeToolOutputMeta[callId];
    if (existingBuf != null && existingMeta != null && existingMeta.turnIdx == idx) {
      existingBuf.write(delta);
      _dirtyToolOutputCallIds.add(callId);
      if (eventSeq > existingMeta.maxSeq) {
        _activeToolOutputMeta[callId] = (
          turnIdx: existingMeta.turnIdx,
          stepIdx: existingMeta.stepIdx,
          maxSeq: eventSeq,
        );
      }
      _cachedTurns = null;
      return;
    }
    if (existingBuf != null) {
      _flushToolOutputBuffers(detach: true);
    }
    _finalizeOpenReasoningSteps(idx);
    final cur = _turns[idx];
    final steps = List<NormalizedStep>.of(cur.steps);
    var nextAssistantText = cur.assistantText;
    if (nextAssistantText.trim().isNotEmpty) {
      final narr = nextAssistantText.trim();
      final preview = narr.split('\n').first;
      steps.add(ReasoningStep(
        id: 'narration-$eventSeq-${steps.length}',
        role: 'prose',
        text: narr,
        collapsedPreview: preview.length > 160 ? '${preview.substring(0, 159)}…' : preview,
      ));
      nextAssistantText = '';
    }
    var stepIdx = steps.indexWhere((s) => s is ToolStep && s.callId == callId);
    final String seedSummary;
    if (stepIdx >= 0) {
      seedSummary = (steps[stepIdx] as ToolStep).summary;
      if (nextAssistantText != cur.assistantText) {
        _turns[idx] = cur.copyWith(
          status: 'streaming',
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(steps),
          assistantText: nextAssistantText,
        );
      }
    } else {
      final resolvedName = name.isEmpty ? 'tool' : name;
      _toolStartedAtMs.putIfAbsent(callId, () => DateTime.now().millisecondsSinceEpoch);
      steps.add(ToolStep(
        callId: callId,
        name: resolvedName,
        title: resolvedName,
        status: 'running',
        hasFullOutput: true,
      ));
      stepIdx = steps.length - 1;
      seedSummary = '';
      _turns[idx] = cur.copyWith(
        status: 'streaming',
        seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
        steps: List.unmodifiable(steps),
        assistantText: nextAssistantText,
      );
    }
    _activeToolOutputBufs[callId] = StringBuffer(seedSummary)..write(delta);
    _activeToolOutputMeta[callId] = (
      turnIdx: idx,
      stepIdx: stepIdx,
      maxSeq: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
    );
    _dirtyToolOutputCallIds.add(callId);
    _cachedTurns = null;
  }

  static String _extractToolOutputDelta(Map<String, dynamic> data) {
    final direct = data['delta'] ?? data['chunk'] ?? data['output'] ?? data['text'];
    if (direct is String && direct.isNotEmpty) return direct;
    if (direct is Map) {
      final nested = direct['delta'] ?? direct['output'] ?? direct['text'] ?? direct['chunk'];
      if (nested is String && nested.isNotEmpty) return nested;
    }
    final chunks = data['chunks'];
    if (chunks is List && chunks.isNotEmpty) {
      final buf = StringBuffer();
      for (final item in chunks) {
        if (item is String) {
          buf.write(item);
        } else if (item is Map) {
          final part = item['delta'] ?? item['output'] ?? item['text'] ?? item['chunk'];
          if (part is String) buf.write(part);
        }
      }
      return buf.toString();
    }
    return '';
  }

  void _finalizeOpenReasoningSteps(int turnIdx) {
    if (turnIdx < 0 || turnIdx >= _turns.length) return;
    final cur = _turns[turnIdx];
    if (_reasoningStartedAtMs.isEmpty || cur.steps.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    List<NormalizedStep>? updated;
    for (var i = 0; i < cur.steps.length; i++) {
      final s = cur.steps[i];
      if (s is ReasoningStep &&
          s.durationMs == null &&
          !s.id.startsWith('narration-')) {
        final started = _reasoningStartedAtMs.remove(s.id);
        if (started != null) {
          updated ??= List<NormalizedStep>.of(cur.steps);
          final elapsed = (now - started).clamp(1, 3600000);
          updated[i] = s.copyWith(durationMs: elapsed);
        }
      }
    }
    if (updated != null) {
      _turns[turnIdx] = cur.copyWith(steps: List.unmodifiable(updated));
      _cachedTurns = null;
    }
  }

  void _appendAssistantText(int idx, String delta, int eventSeq) {
    if (_activeReasonBuf != null) _flushReasonBuffer(detach: true);
    if (_activeToolOutputBufs.isNotEmpty) _flushToolOutputBuffers(detach: true);
    _finalizeOpenReasoningSteps(idx);
    if (_activeTextBuf != null && _activeTextTurnIdx != idx) {
      _flushTextBuffer(detach: true);
    }
    if (_activeTextBuf == null) {
      final cur = _turns[idx];
      _activeTextBuf = StringBuffer(cur.assistantText);
      _activeTextTurnIdx = idx;
      _activeTextMaxSeq = cur.seqEnd;
    }
    _activeTextBuf!.write(delta);
    _activeTextDirty = true;
    if (eventSeq > _activeTextMaxSeq) _activeTextMaxSeq = eventSeq;
    _cachedTurns = null;
  }

  void _appendReasoningText(int idx, String? explicitId, String delta, int eventSeq) {
    if (_activeTextBuf != null) _flushTextBuffer(detach: true);
    if (_activeToolOutputBufs.isNotEmpty) _flushToolOutputBuffers(detach: true);
    // If the assistant already emitted intermediate prose and is now starting a new thinking
    // block, preserve that prose chronologically in `steps` before appending the new thinking!
    final preCur = _turns[idx];
    if (preCur.assistantText.trim().isNotEmpty) {
      if (_activeReasonBuf != null) _flushReasonBuffer(detach: true);
      final narr = preCur.assistantText.trim();
      final promotedSteps = List<NormalizedStep>.of(preCur.steps)
        ..add(ReasoningStep(
          id: 'narration-$eventSeq-${preCur.steps.length}',
          role: 'prose',
          text: narr,
          collapsedPreview: _previewLine(narr),
        ));
      _turns[idx] = preCur.copyWith(
        status: 'streaming',
        seqEnd: eventSeq > preCur.seqEnd ? eventSeq : preCur.seqEnd,
        steps: List.unmodifiable(promotedSteps),
        assistantText: '',
      );
      _cachedTurns = null;
    }
    // Fast path: appending into the currently buffered reasoning step!
    if (_activeReasonBuf != null && _activeReasonTurnIdx == idx) {
      final cur = _turns[idx];
      if (_activeReasonStepIdx >= 0 && _activeReasonStepIdx < cur.steps.length) {
        final step = cur.steps[_activeReasonStepIdx];
        if (step is ReasoningStep &&
            ((explicitId != null && explicitId.isNotEmpty && step.id == explicitId) ||
                ((explicitId == null || explicitId.isEmpty) &&
                    _activeReasonStepIdx == cur.steps.length - 1 &&
                    !step.isIntermediateProse))) {
          _activeReasonBuf!.write(delta);
          _activeReasonDirty = true;
          if (eventSeq > _activeReasonMaxSeq) _activeReasonMaxSeq = eventSeq;
          _cachedTurns = null;
          return;
        }
      }
      _flushReasonBuffer(detach: true);
    } else if (_activeReasonBuf != null) {
      _flushReasonBuffer(detach: true);
    }

    final cur = _turns[idx];
    final steps = List<NormalizedStep>.of(cur.steps);
    int existingStepIdx = -1;
    if (explicitId != null && explicitId.isNotEmpty) {
      existingStepIdx = steps.lastIndexWhere((s) => s is ReasoningStep && s.id == explicitId);
    } else if (steps.isNotEmpty &&
        steps.last is ReasoningStep &&
        !(steps.last as ReasoningStep).isIntermediateProse) {
      existingStepIdx = steps.length - 1;
    }
    if (existingStepIdx >= 0) {
      final prev = steps[existingStepIdx] as ReasoningStep;
      _activeReasonBuf = StringBuffer(prev.text)..write(delta);
      _activeReasonTurnIdx = idx;
      _activeReasonStepIdx = existingStepIdx;
      _activeReasonMaxSeq = eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd;
      _activeReasonDirty = true;
      _cachedTurns = null;
    } else {
      final stepId = (explicitId != null && explicitId.isNotEmpty)
          ? explicitId
          : 'reason-${cur.turnId}-${steps.length}';
      _reasoningStartedAtMs.putIfAbsent(
        stepId,
        () => DateTime.now().millisecondsSinceEpoch,
      );
      _uncommittedReasoningId = stepId;
      steps.add(ReasoningStep(
        id: stepId,
        text: delta,
        collapsedPreview: _previewLine(delta),
      ));
      _turns[idx] = cur.copyWith(
        status: 'streaming',
        seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
        steps: List.unmodifiable(steps),
      );
      _activeReasonBuf = StringBuffer(delta);
      _activeReasonTurnIdx = idx;
      _activeReasonStepIdx = steps.length - 1;
      _activeReasonMaxSeq = _turns[idx].seqEnd;
      _activeReasonDirty = false;
      _cachedTurns = null;
    }
  }

  /// Returns true only for the existing prompt's own transient inbox occurrence.
  /// Always show deliveries without a matching identity as independent items.
  bool observePromptInboxItem({required String messageId, String? requestId}) {
    if (_turns.isEmpty || messageId.isEmpty || requestId == null ||
        !requestId.startsWith('client-turn-')) {
      return false;
    }
    final tail = _turns.last;
    final userId = tail.userMessage?.id;
    if (tail.isSteer || userId == null) return false;
    if (userId == 'u-$requestId' && tail.isStreaming) {
      final old = _openingClaim;
      if (old != null && old.stableKey == tail.stableKey && old.messageId != messageId) {
        return false;
      }
      _openingClaim = (stableKey: tail.stableKey, messageId: messageId);
      return true;
    }
    return tail.stableKey == requestId && userId == messageId;
  }

  void replaceAll(List<NormalizedTurn> turns) {
    if (turns.isEmpty || turns.last.stableKey != _openingClaim?.stableKey) {
      _openingClaim = null;
    }
    if (_replayAliases.isNotEmpty) {
      _replayAliases.removeWhere((alias, canonical) =>
          !turns.any((t) => t.turnId == canonical && 'steer-${t.userMessage?.id}' == alias));
    }
    _uncommittedReasoningId = null;
    _activeTextBuf = null;
    _activeTextTurnIdx = -1;
    _activeTextMaxSeq = 0;
    _activeTextDirty = false;
    _activeReasonBuf = null;
    _activeReasonTurnIdx = -1;
    _activeReasonStepIdx = -1;
    _activeReasonMaxSeq = 0;
    _activeReasonDirty = false;
    _activeToolOutputBufs.clear();
    _activeToolOutputMeta.clear();
    _dirtyToolOutputCallIds.clear();
    // Preserve monotonic start timestamps for reasoning/tool steps that are still live
    // across periodic bundle resyncs so duration badges never silently disappear!
    final activeReasoningIds = <String>{};
    final activeToolIds = <String>{};
    for (final turn in turns) {
      if (!turn.isStreaming) continue;
      for (final step in turn.steps) {
        if (step is ReasoningStep &&
            step.durationMs == null &&
            !step.id.startsWith('narration-')) {
          activeReasoningIds.add(step.id);
        } else if (step is ToolStep && step.status == 'running') {
          activeToolIds.add(step.callId);
        }
      }
    }
    _reasoningStartedAtMs.removeWhere((id, _) => !activeReasoningIds.contains(id));
    _toolStartedAtMs.removeWhere((id, _) => !activeToolIds.contains(id));
    _turns
      ..clear()
      ..addAll(turns);
    _invalidateCache();
  }

  /// Apply a single stream frame belonging to a `session:<id>` channel.
  /// Returns `true` when the turn list changed.
  bool apply(StreamFrame frame) {
    final type = frame.type;
    if (type == null) return false;
    var data = frame.dataMap ?? const <String, dynamic>{};
    if (_replayAliases.isNotEmpty) {
      final canonical = _replayAliases[data['turnId']];
      if (canonical != null) data = {...data, 'turnId': canonical};
    }
    // Only use DSH's per-session event seq (`eventSeq` / `raw.seq`) for `seqStart`/`seqEnd`,
    // never StreamHub's global ring sequence (`frame.seq`), so `session/fork(atSeq)` stays exact.
    final rawMap = data['raw'] is Map<String, dynamic> ? data['raw'] as Map<String, dynamic> : null;
    final eventSeq = (data['eventSeq'] as num?)?.toInt() ?? (rawMap?['seq'] as num?)?.toInt() ?? 0;
    final fallbackIdSeq = eventSeq > 0 ? eventSeq : (frame.seq ?? 0);

    switch (type) {
      case 'turn.start':
      case 'session.turn_start':
        final turnId = (data['turnId'] ?? 'turn-$fallbackIdSeq').toString();
        final existingIdx = _turns.indexWhere((t) => t.turnId == turnId);
        if (existingIdx >= 0) {
          final existing = _turns[existingIdx];
          if (!existing.isStreaming && eventSeq > 0 && eventSeq <= existing.seqEnd) {
            return false;
          }
          _flushBuffers();
          _turns[existingIdx] = existing.copyWith(
            status: 'streaming',
            seqEnd: eventSeq > existing.seqEnd ? eventSeq : existing.seqEnd,
          );
        } else {
          _flushBuffers();
          final userMsg = data['userMessage'] is Map<String, dynamic>
              ? NormalizedUserMessage.fromJson(data['userMessage'] as Map<String, dynamic>)
              : null;
          // Reconcile client-optimistic streaming turn instead of creating a duplicate bubble!
          final optIdx = _findOptimisticStreamingTurnIndex();
          if (optIdx >= 0) {
            final prev = _turns[optIdx];
            _turns[optIdx] = NormalizedTurn(
              turnId: turnId,
              stableKey: prev.stableKey,
              assistantMessageId: prev.assistantMessageId,
              seqStart: eventSeq > 0 ? eventSeq : prev.seqStart,
              seqEnd: eventSeq > prev.seqEnd ? eventSeq : prev.seqEnd,
              status: 'streaming',
              userMessage: _mergeUserMessages(prev.userMessage, userMsg),
              steps: prev.steps,
              assistantText: prev.assistantText,
              deliverables: prev.deliverables,
              usage: prev.usage,
            );
          } else {
            // Settle any prior unclosed streaming turn so a dropped `turn.end` never leaves
            // two concurrent streaming bubbles on screen!
            for (var i = 0; i < _turns.length; i++) {
              if (_turns[i].status == 'streaming') {
                final settledSteps = _turns[i]
                    .steps
                    .map((s) => s is ToolStep && s.status == 'running' ? s.copyWith(status: 'ok') : s)
                    .toList(growable: false);
                _turns[i] = _turns[i].copyWith(status: 'completed', steps: settledSteps);
              }
            }
            _turns.add(NormalizedTurn(
              turnId: turnId,
              seqStart: eventSeq,
              seqEnd: eventSeq,
              status: 'streaming',
              userMessage: userMsg,
            ));
          }
        }
        _invalidateCache();
        return true;

      case 'text.delta':
      case 'session.text_delta':
        final delta = (data['delta'] ?? data['text'] ?? data['chunk'] ?? '').toString();
        if (delta.isEmpty) return false;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) return false;
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _appendAssistantText(idx, delta, eventSeq);
        return true;

      case 'reasoning.delta':
      case 'thinking.delta':
      case 'session.reasoning_delta':
        final delta = (data['delta'] ?? data['text'] ?? data['chunk'] ?? '').toString();
        if (delta.isEmpty) return false;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) return false;
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _appendReasoningText(idx, data['id']?.toString(), delta, eventSeq);
        return true;

      case 'tool.call':
      case 'session.tool_call':
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) return false;
        _flushBuffers();
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _finalizeOpenReasoningSteps(idx);
        final cur = _turns[idx];
        final callId = (data['callId'] ?? data['id'] ?? 'call-$fallbackIdSeq').toString();
        _toolStartedAtMs.putIfAbsent(callId, () => DateTime.now().millisecondsSinceEpoch);
        final name = (data['name'] ?? 'tool').toString();
        final title = (data['title'] ?? name).toString();
        final steps = List<NormalizedStep>.of(cur.steps);
        var nextAssistantText = cur.assistantText;
        if (nextAssistantText.trim().isNotEmpty) {
          final narr = nextAssistantText.trim();
          final preview = narr.split('\n').first;
          steps.add(ReasoningStep(
            id: 'narration-$fallbackIdSeq-${steps.length}',
            role: 'prose',
            text: narr,
            collapsedPreview: preview.length > 160 ? '${preview.substring(0, 159)}…' : preview,
          ));
          nextAssistantText = '';
        }
        final existIdx = steps.indexWhere((s) => s is ToolStep && s.callId == callId);
        final prevSub = existIdx >= 0 ? (steps[existIdx] as ToolStep).subagentSessionId : null;
        final prevImages = existIdx >= 0 ? (steps[existIdx] as ToolStep).images : const <Map<String, dynamic>>[];
        final toolStep = ToolStep(
          callId: callId,
          name: name,
          title: title,
          status: 'running',
          summary: (data['summary'] ?? '').toString(),
          hasFullOutput: data['hasFullOutput'] == true,
          subagentSessionId: data['subagentSessionId']?.toString() ?? prevSub,
          images: prevImages,
        );
        if (existIdx >= 0) {
          steps[existIdx] = toolStep;
        } else {
          steps.add(toolStep);
        }
        _turns[idx] = cur.copyWith(
          status: 'streaming',
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(steps),
          assistantText: nextAssistantText,
        );
        _invalidateCache();
        return true;

      case 'tool.output':
      case 'tool.delta':
      case 'session.tool_output':
      case 'session.tool_delta':
        final delta = _extractToolOutputDelta(data);
        if (delta.isEmpty) return false;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) return false;
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        final rawCallId = (data['callId'] ?? data['id'] ?? '').toString();
        final resolvedCallId = rawCallId.isNotEmpty
            ? rawCallId
            : _resolveFallbackRunningToolCallId(idx, fallbackIdSeq);
        final name = (data['name'] ?? 'tool').toString();
        _appendToolOutput(idx, resolvedCallId, name, delta, eventSeq);
        return true;

      case 'tool.result':
      case 'session.tool_result':
        _flushBuffers();
        final idx = _ensureActiveTurnIndex(data['turnId']?.toString(), eventSeq);
        final cur = _turns[idx];
        final callId = (data['callId'] ?? data['id'] ?? '').toString();
        final startedAt = _toolStartedAtMs.remove(callId);
        final explicitDur = (data['durationMs'] as num?)?.toInt();
        final fallbackDur = explicitDur ??
            (startedAt != null
                ? (DateTime.now().millisecondsSinceEpoch - startedAt).clamp(1, 3600000)
                : null);
        final isError = data['isError'] == true || data['status'] == 'error';
        final steps = List<NormalizedStep>.of(cur.steps);
        final existIdx = steps.indexWhere((s) => s is ToolStep && s.callId == callId);
        final rawImages = data['images'];
        final incomingImages = rawImages is List
            ? rawImages.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList(growable: false)
            : const <Map<String, dynamic>>[];
        if (existIdx >= 0) {
          final prev = steps[existIdx] as ToolStep;
          steps[existIdx] = prev.copyWith(
            status: isError ? 'error' : 'ok',
            summary: data['summary']?.toString() ?? prev.summary,
            hasFullOutput: data['hasFullOutput'] == true || prev.hasFullOutput,
            durationMs: fallbackDur ?? prev.durationMs,
            subagentSessionId: data['subagentSessionId']?.toString() ?? prev.subagentSessionId,
            images: incomingImages.isNotEmpty ? incomingImages : prev.images,
          );
        } else {
          final name = (data['name'] ?? 'tool').toString();
          steps.add(ToolStep(
            callId: callId.isEmpty ? 'call-$fallbackIdSeq' : callId,
            name: name,
            title: (data['title'] ?? name).toString(),
            status: isError ? 'error' : 'ok',
            summary: (data['summary'] ?? '').toString(),
            hasFullOutput: data['hasFullOutput'] == true,
            durationMs: fallbackDur,
            subagentSessionId: data['subagentSessionId']?.toString(),
            images: incomingImages,
          ));
        }
        _turns[idx] = cur.copyWith(
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(steps),
        );
        _invalidateCache();
        return true;

      case 'action_card':
      case 'session.action_card':
        _flushBuffers();
        final idx = _ensureActiveTurnIndex(data['turnId']?.toString(), eventSeq);
        final cur = _turns[idx];
        final card = ActionCardStep.fromJson(data);
        final steps = List<NormalizedStep>.of(cur.steps);
        final existIdx = steps.indexWhere((s) => s is ActionCardStep && s.id == card.id);
        if (existIdx >= 0) {
          steps[existIdx] = card;
        } else {
          steps.add(card);
        }
        _turns[idx] = cur.copyWith(
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(steps),
        );
        _invalidateCache();
        return true;

      case 'notice':
      case 'session.notice':
        _flushBuffers();
        final idx = _ensureActiveTurnIndex(data['turnId']?.toString(), eventSeq);
        final cur = _turns[idx];
        final notice = NoticeStep.fromJson(data);
        final steps = List<NormalizedStep>.of(cur.steps);
        if (!steps.any((s) => s is NoticeStep && s.level == notice.level && s.text == notice.text)) {
          steps.add(notice);
        }
        _turns[idx] = cur.copyWith(
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(steps),
        );
        _invalidateCache();
        return true;

      case 'turn.snapshot':
        _flushBuffers();
        if (data['turns'] is List<dynamic>) {
          final prevById = <String, NormalizedTurn>{
            for (final t in _turns) t.turnId: t,
          };
          final pendingOpt = _turns.isNotEmpty &&
                  _turns.last.isStreaming &&
                  _turns.last.turnId.startsWith('client-turn-')
              ? _turns.last
              : null;
          final snapshotNotRunning =
              data['sessionRunning'] == false || data['running'] == false;
          final isAuthoritative = data['authoritative'] == true;
          final parsed = (data['turns'] as List<dynamic>)
              .whereType<Map<String, dynamic>>()
              .map((raw) {
                final t = NormalizedTurn.fromJson(raw);
                final prev = prevById[t.turnId];
                if (prev != null) {
                  final enrichedSteps = _preserveStepDurations(prev.steps, t.steps);
                  if (prev.isStreaming) {
                    final snapshotSettled = (snapshotNotRunning || isAuthoritative) &&
                        t.status == 'completed' &&
                        !t.isStreaming &&
                        !enrichedSteps.any((s) => s is ToolStep && s.status == 'running') &&
                        t.assistantText.length >= prev.assistantText.length &&
                        (t.assistantText.isNotEmpty ||
                            enrichedSteps.length >= prev.steps.length);
                    final hasTerminal = t.usage != null ||
                        t.deliverables.isNotEmpty ||
                        (t.errorMessage?.isNotEmpty == true) ||
                        t.status == 'cancelled' ||
                        t.status == 'interrupted' ||
                        t.status == 'error' ||
                        snapshotSettled;
                    final alreadyPromoted = _shouldClearPromotedNarration(prev, t);
                    final mergedText = alreadyPromoted
                        ? t.assistantText
                        : ((!hasTerminal && prev.assistantText.length > t.assistantText.length)
                            ? prev.assistantText
                            : t.assistantText);
                    final mergedSteps = (!hasTerminal && prev.steps.length > enrichedSteps.length)
                        ? prev.steps
                        : enrichedSteps;
                    final mergedStatus = (!hasTerminal && !t.isStreaming && (mergedText.isNotEmpty || mergedSteps.isNotEmpty))
                        ? 'streaming'
                        : t.status;
                    final mergedUser = _mergeUserMessages(prev.userMessage, t.userMessage);
                    if (prev.status == mergedStatus &&
                        prev.assistantText == mergedText &&
                        prev.assistantMessageId == t.assistantMessageId &&
                        prev.seqStart == t.seqStart &&
                        prev.seqEnd == t.seqEnd &&
                        prev.errorCode == t.errorCode &&
                        _usageEquivalent(prev.usage, t.usage) &&
                        _stepsEquivalent(prev.steps, mergedSteps) &&
                        prev.errorMessage == t.errorMessage &&
                        _deliverablesEquivalent(prev.deliverables, t.deliverables) &&
                        identical(prev.userMessage, mergedUser)) {
                      return prev;
                    }
                    return t.copyWith(
                      stableKey: prev.stableKey,
                      status: mergedStatus,
                      assistantText: mergedText,
                      userMessage: mergedUser,
                      steps: mergedSteps,
                    );
                  }
                  final mergedUser = _mergeUserMessages(prev.userMessage, t.userMessage);
                  if (prev.status == t.status &&
                      prev.assistantText == t.assistantText &&
                      prev.assistantMessageId == t.assistantMessageId &&
                      prev.seqStart == t.seqStart &&
                      prev.seqEnd == t.seqEnd &&
                      prev.errorCode == t.errorCode &&
                      _usageEquivalent(prev.usage, t.usage) &&
                      _stepsEquivalent(prev.steps, enrichedSteps) &&
                      prev.errorMessage == t.errorMessage &&
                      _deliverablesEquivalent(prev.deliverables, t.deliverables) &&
                      identical(prev.userMessage, mergedUser)) {
                    return prev;
                  }
                  return t.copyWith(
                    stableKey: prev.stableKey,
                    userMessage: mergedUser,
                    steps: enrichedSteps,
                  );
                }
                return t;
              })
              .toList();
          // The open turn is intentionally absent from the display page. Keep
          // its existing bubble while the first user/message is still pending.
          // A completed/authoritative page must still be allowed to clear it.
          if (pendingOpt == null && _turns.isNotEmpty && !isAuthoritative && !snapshotNotRunning) {
            final tail = _turns.last;
            final opening = data['openingTurnId'];
            final knownClaim = opening == null && _openingClaim?.stableKey == tail.stableKey &&
                (tail.userMessage?.id.startsWith('u-client-turn-') ?? false);
            if (tail.isStreaming && tail.stableKey.startsWith('client-turn-') &&
                (tail.turnId == opening || knownClaim) &&
                !parsed.any((t) => t.turnId == tail.turnId)) {
              parsed.add(tail);
            }
          }
          if (pendingOpt != null) {
            final optUserText = pendingOpt.userMessage?.text.trim() ?? '';
            final optHasAtt = pendingOpt.userMessage?.attachments.isNotEmpty ?? false;
            final lastSnap = parsed.isNotEmpty ? parsed.last : null;
            final isNewOrLiveSnap =
                lastSnap != null && (!prevById.containsKey(lastSnap.turnId) || lastSnap.isStreaming);
            final alreadyPresent = isNewOrLiveSnap &&
                ((optUserText.isNotEmpty &&
                        _userTextsMatch(optUserText, lastSnap.userMessage?.text.trim() ?? '')) ||
                    (optUserText.isEmpty && optHasAtt && (lastSnap.userMessage?.attachments.isNotEmpty ?? false)));
            if (!alreadyPresent) {
              parsed.add(pendingOpt);
            } else {
              // Preserve the optimistic turn's stableKey, steps metadata, user photo bytes, and
              // live streaming progress so TurnView & _AssistantBody never remount or regress!
              final enrichedSteps = _preserveStepDurations(pendingOpt.steps, lastSnap.steps);
              final keepStreaming = pendingOpt.isStreaming &&
                  !lastSnap.isStreaming &&
                  lastSnap.usage == null &&
                  lastSnap.deliverables.isEmpty &&
                  lastSnap.status == 'completed' &&
                  lastSnap.assistantText.length <= pendingOpt.assistantText.length &&
                  enrichedSteps.length <= pendingOpt.steps.length;
              parsed[parsed.length - 1] = lastSnap.copyWith(
                stableKey: pendingOpt.stableKey,
                status: keepStreaming ? 'streaming' : lastSnap.status,
                assistantText: (keepStreaming &&
                        pendingOpt.assistantText.length > lastSnap.assistantText.length)
                    ? pendingOpt.assistantText
                    : lastSnap.assistantText,
                steps: (keepStreaming && pendingOpt.steps.length > enrichedSteps.length)
                    ? pendingOpt.steps
                    : enrichedSteps,
                userMessage: _mergeUserMessages(pendingOpt.userMessage, lastSnap.userMessage),
              );
            }
          }
          // Preserve older turns previously prepended by `loadOlderTurns()` so live
          // `turn.snapshot` updates never wipe paginated chat history!
          // Skip reconciled optimistic `client-turn-*` shells (seqEnd == 0 / matching stableKey).
          if (_turns.isNotEmpty && parsed.isNotEmpty) {
            final snapIds = <String>{for (final t in parsed) t.turnId};
            final snapStableKeys = <String>{for (final t in parsed) t.stableKey};
            final minSnapSeq = parsed
                .map((t) => t.seqStart)
                .where((s) => s > 0)
                .fold<int>(0x7fffffff, (a, b) => a < b ? a : b);
            final olderPrefix = <NormalizedTurn>[];
            for (final t in _turns) {
              if (snapIds.contains(t.turnId) || snapStableKeys.contains(t.stableKey)) break;
              if (t.turnId.startsWith('client-turn-')) continue;
              if (minSnapSeq > 0 && minSnapSeq < 0x7fffffff && t.seqEnd > 0 && t.seqEnd < minSnapSeq) {
                olderPrefix.add(t);
              }
            }
            if (olderPrefix.isNotEmpty) {
              parsed.insertAll(0, olderPrefix);
            }
          }
          replaceAll(parsed);
          return true;
        }
        if (data['turn'] is Map<String, dynamic>) {
          final snap = NormalizedTurn.fromJson(data['turn'] as Map<String, dynamic>);
          final idx = _turns.indexWhere((t) => t.turnId == snap.turnId);
          if (idx >= 0) {
            final prev = _turns[idx];
            _turns[idx] = snap.copyWith(
              stableKey: prev.stableKey,
              steps: _preserveStepDurations(prev.steps, snap.steps),
              userMessage: _mergeUserMessages(prev.userMessage, snap.userMessage),
              assistantMessageId: snap.assistantMessageId ?? prev.assistantMessageId,
            );
          } else {
            final optIdx = _findOptimisticStreamingTurnIndex();
            if (optIdx >= 0) {
              final prev = _turns[optIdx];
              _turns[optIdx] = snap.copyWith(
                stableKey: prev.stableKey,
                steps: _preserveStepDurations(prev.steps, snap.steps),
                userMessage: _mergeUserMessages(prev.userMessage, snap.userMessage),
                assistantMessageId: snap.assistantMessageId ?? prev.assistantMessageId,
              );
            } else {
              _turns.add(snap);
            }
          }
          _invalidateCache();
          return true;
        }
        return false;

      case 'turn.delta':
        return _applyTurnDelta(data, eventSeq, fallbackIdSeq);

      case 'session.event':
        _flushBuffers();
        final norm = data['normalizedTurn'];
        if (norm is Map<String, dynamic>) {
          final alias = norm['turnId'];
          final user = norm['userMessage'];
          final mid = user is Map ? user['id'] : null;
          if (norm['isSteer'] == true && mid is String && mid.isNotEmpty &&
              alias is String && alias == 'steer-$mid') {
            final original = _turns.reversed.take(64).where((t) => t.userMessage?.id == mid).firstOrNull;
            if (original != null && original.turnId != alias) {
              _replayAliases[alias] = original.turnId;
              if (_replayAliases.length > 64) _replayAliases.remove(_replayAliases.keys.first);
              return false;
            }
          }
          var canonical = _replayAliases[alias];
          // Legacy stream hubs synthesize turn-<event sequence> when a
          // resubscription loses the open turn. Bind this event only; a
          // later real turn may legitimately use that same numeric ID.
          if (canonical == null && mid is String && mid.isNotEmpty &&
              eventSeq > 0 && norm['isSteer'] != true && _turns.isNotEmpty) {
            final fallback = alias == 'turn-$eventSeq';
            final known = _turns.reversed.take(64).where((t) => t.userMessage?.id == mid).firstOrNull;
            if (known != null && (fallback || known.turnId == alias)) {
              // Replaying a covered event must not reopen a finished reply.
              if (eventSeq <= known.seqEnd && !known.isStreaming) return false;
              if (fallback) canonical = known.turnId;
            } else if (fallback) {
              final tail = _turns.last;
              final claim = _openingClaim;
              if (claim != null && claim.stableKey == tail.stableKey && claim.messageId == mid &&
                  tail.isStreaming && !tail.turnId.startsWith('client-turn-') &&
                  (tail.userMessage?.id.startsWith('u-client-turn-') ?? false)) {
                canonical = tail.turnId;
              }
            }
          }
          final snap = NormalizedTurn.fromJson(canonical == null
              ? norm : {...norm, 'turnId': canonical, 'isSteer': false});
          return _mergeNormalizedTurn(snap, eventSeq);
        }
        return false;

      case 'session.stream_end':
        _flushBuffers();
        var changed = false;
        for (var i = 0; i < _turns.length; i++) {
          final t = _turns[i];
          if (!t.isStreaming) continue;
          final settled = <NormalizedStep>[
            for (final s in t.steps)
              (s is ToolStep && s.status == 'running') ? s.copyWith(status: 'ok') : s,
          ];
          var finalText = t.assistantText;
          if (finalText.trim().isEmpty) {
            for (var j = settled.length - 1; j >= 0; j--) {
              final s = settled[j];
              if (s is ReasoningStep && s.isIntermediateProse && s.text.trim().isNotEmpty) {
                finalText = s.text;
                settled.removeAt(j);
                break;
              }
            }
          }
          _turns[i] = t.copyWith(
            status: 'completed',
            steps: List.unmodifiable(settled),
            assistantText: finalText,
          );
          changed = true;
        }
        if (changed) _invalidateCache();
        return changed;

      case 'turn.end':
      case 'turn.completed':
      case 'session.turn_end':
        _flushBuffers();
        final rawObj = data['raw'] is Map<String, dynamic>
            ? data['raw'] as Map<String, dynamic>
            : data;
        final rawData = rawObj['data'] is Map<String, dynamic>
            ? rawObj['data'] as Map<String, dynamic>
            : data;
        final rawEndTurnId = (data['turnId'] ?? rawData['turnId'])?.toString();
        String? endTurnId = rawEndTurnId;
        final rawReasonPre = rawData['reason'] ?? data['reason'] ?? data['status'] ?? 'completed';
        final reasonPre = rawReasonPre is Map<String, dynamic>
            ? (rawReasonPre['kind'] ?? rawReasonPre['status'] ?? 'completed').toString()
            : rawReasonPre.toString();
        final hasErrPayloadPre = reasonPre == 'error' ||
            reasonPre == 'interrupted' ||
            (data['errorMessage']?.toString().isNotEmpty ?? false) ||
            data['error'] != null ||
            rawData['error'] != null;
        if (endTurnId != null && endTurnId.isNotEmpty) {
          final matchedIdx = _turns.indexWhere((t) => t.turnId == endTurnId);
          if (_turns.isNotEmpty && _turns.last.isStreaming && _turns.last.turnId != endTurnId) {
            if (_turns.last.isSteer &&
                matchedIdx >= 0 &&
                matchedIdx < _turns.length - 1 &&
                _turns[matchedIdx].status == 'completed') {
              // Parent turn's `turn/end` closing an active mid-turn steer segment!
              endTurnId = _turns.last.turnId;
            } else if ((matchedIdx < 0 && !_turns.last.turnId.startsWith('client-turn-')) ||
                (matchedIdx >= 0 && matchedIdx < _turns.length - 1 && !_turns[matchedIdx].isStreaming)) {
              // Ignore stale completion for an unknown older turn OR an already-cancelled
              // interrupted turn while a newer streaming/interrupt turn is active at the tail!
              return false;
            }
          } else if (matchedIdx < 0 &&
              !hasErrPayloadPre &&
              (_turns.isEmpty || !_turns.last.isStreaming)) {
            // Stale completion for an unknown turn when nothing is streaming -> never spawn a blank phantom turn!
            return false;
          }
        }
        _uncommittedReasoningId = null;
        final idx = _ensureActiveTurnIndex(
          endTurnId,
          eventSeq,
        );
        _finalizeOpenReasoningSteps(idx);
        for (final step in _turns[idx].steps) {
          if (step is ToolStep) {
            _toolStartedAtMs.remove(step.callId);
          }
        }
        final cur = _turns[idx];
        final rawReason = rawData['reason'] ?? data['reason'] ?? data['status'] ?? 'completed';
        final reason = rawReason is Map<String, dynamic>
            ? (rawReason['kind'] ?? rawReason['status'] ?? 'completed').toString()
            : rawReason.toString();
        bool hasTruthyErr(Object? v) =>
            v != null && v != false && !(v is String && v.trim().isEmpty);
        String? errMsg = data['errorMessage']?.toString();
        String? errCode = data['errorCode']?.toString();
        if (errMsg == null || errMsg.isEmpty) {
          if (rawReason is Map<String, dynamic> && rawReason['error'] is Map<String, dynamic>) {
            final re = rawReason['error'] as Map<String, dynamic>;
            errCode ??= re['code']?.toString();
            errMsg = (re['message'] ?? re['detail'] ?? re['error'])?.toString();
          } else if (rawData['error'] is Map<String, dynamic>) {
            final re = rawData['error'] as Map<String, dynamic>;
            errCode ??= re['code']?.toString();
            errMsg = (re['message'] ?? re['detail'] ?? re['error'])?.toString();
          } else if (hasTruthyErr(rawData['error'])) {
            errMsg = rawData['error'].toString();
          } else if (hasTruthyErr(data['error'])) {
            errMsg = data['error'].toString();
          }
        }
        if ((errMsg == null || errMsg.isEmpty) && reason == 'interrupted') {
          errMsg = '本轮回复已被中断';
        }
        final hasErr = reason == 'error' ||
            reason == 'interrupted' ||
            (errMsg != null && errMsg.isNotEmpty) ||
            hasTruthyErr(data['error']) ||
            hasTruthyErr(rawData['error']);
        final nextStatus = (reason == 'cancelled' || (reason == 'aborted' && !hasErr))
            ? 'cancelled'
            : (hasErr ? 'error' : 'completed');
        // Settle any unfinished running ToolSteps so spinners never freeze after turn completion.
        final settledToolStatus = nextStatus == 'cancelled'
            ? 'cancelled'
            : (nextStatus == 'error' ? 'error' : 'ok');
        final nextSteps = <NormalizedStep>[
          for (final s in cur.steps)
            (s is ToolStep && s.status == 'running') ? s.copyWith(status: settledToolStatus) : s,
        ];
        var nextAssistantText = cur.assistantText;
        if (nextStatus != 'streaming' && nextAssistantText.trim().isEmpty) {
          for (var i = nextSteps.length - 1; i >= 0; i--) {
            final s = nextSteps[i];
            if (s is ReasoningStep && s.isIntermediateProse && s.text.trim().isNotEmpty) {
              nextAssistantText = s.text;
              nextSteps.removeAt(i);
              break;
            }
          }
        }
        if (errMsg != null && errMsg.isNotEmpty) {
          final label = (errCode != null && errCode.isNotEmpty) ? '[$errCode] $errMsg' : errMsg;
          final already = nextSteps.any((s) => s is NoticeStep && s.level == 'error' && s.text == label);
          if (!already) {
            nextSteps.add(NoticeStep(level: 'error', text: label));
          }
        }
        final usage = (rawData['usage'] ?? data['usage']) is Map<String, dynamic>
            ? TurnUsage.fromJson((rawData['usage'] ?? data['usage']) as Map<String, dynamic>)
            : cur.usage;
        final deliverables = data['deliverables'] is List<dynamic>
            ? (data['deliverables'] as List<dynamic>)
                .whereType<Map<String, dynamic>>()
                .toList(growable: false)
            : cur.deliverables;
        _turns[idx] = cur.copyWith(
          status: nextStatus,
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(nextSteps),
          assistantText: nextAssistantText,
          usage: usage,
          deliverables: deliverables,
          errorCode: errCode ?? cur.errorCode,
          errorMessage: (errMsg != null && errMsg.isNotEmpty) ? errMsg : cur.errorMessage,
        );
        _invalidateCache();
        return true;

      case 'turn.error':
      case 'session.stream_error':
        _flushBuffers();
        final rawObj = data['raw'] is Map<String, dynamic>
            ? data['raw'] as Map<String, dynamic>
            : data;
        final rawErr = rawObj['error'] ?? data['error'];
        String? errCode = (data['errorCode'] ?? data['code'])?.toString();
        String msg = (data['errorMessage'] ?? data['message'] ?? '').toString();
        if (msg.isEmpty) {
          if (rawErr is Map<String, dynamic>) {
            errCode ??= rawErr['code']?.toString();
            msg = (rawErr['message'] ?? rawErr['detail'] ?? rawErr['error'] ?? '').toString();
          } else if (rawErr != null && rawErr != false) {
            msg = rawErr.toString();
          }
        }
        if (msg.isEmpty) {
          msg = type == 'turn.error' ? '本轮执行出错' : '流式连接异常';
        }
        _uncommittedReasoningId = null;
        final idx = _ensureActiveTurnIndex(data['turnId']?.toString(), eventSeq);
        _finalizeOpenReasoningSteps(idx);
        for (final step in _turns[idx].steps) {
          if (step is ToolStep) {
            _toolStartedAtMs.remove(step.callId);
          }
        }
        final cur = _turns[idx];
        final label = (errCode != null && errCode.isNotEmpty) ? '[$errCode] $msg' : msg;
        final nextSteps = <NormalizedStep>[
          for (final s in cur.steps)
            (s is ToolStep && s.status == 'running') ? s.copyWith(status: 'error') : s,
        ];
        if (!nextSteps.any((s) => s is NoticeStep && s.level == 'error' && s.text == label)) {
          nextSteps.add(NoticeStep(level: 'error', text: label));
        }
        _turns[idx] = cur.copyWith(
          status: 'error',
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(nextSteps),
          errorCode: (errCode != null && errCode.isNotEmpty) ? errCode : cur.errorCode,
          errorMessage: msg,
        );
        _invalidateCache();
        return true;

      default:
        return false;
    }
  }

  static String _extractChunkText(Map<String, dynamic> rawChunk) {
    final direct = rawChunk['text'] ?? rawChunk['delta'] ?? rawChunk['chunk'];
    if (direct is String && direct.isNotEmpty) return direct;
    final texts = rawChunk['texts'];
    if (texts is List && texts.isNotEmpty) {
      return texts.map((e) => e?.toString() ?? '').join();
    }
    return '';
  }

  bool _applyTurnDelta(Map<String, dynamic> data, int eventSeq, int fallbackIdSeq) {
    final chunks = <dynamic>[
      if (data['chunks'] is List<dynamic>) ...(data['chunks'] as List<dynamic>),
      if (data['chunks'] is! List<dynamic> && data['chunk'] != null) data['chunk'],
    ];
    if (chunks.isEmpty) return false;
    var changed = false;
    for (final rawChunk in chunks) {
      if (rawChunk is! Map<String, dynamic>) continue;
      final rawType = rawChunk['type']?.toString() ?? '';
      final rawKind = rawChunk['kind']?.toString() ?? '';
      final cType = (rawType.isEmpty || rawType == 'chunk')
          ? (rawKind.isNotEmpty ? rawKind : rawType)
          : rawType;
      final text = _extractChunkText(rawChunk);
      if (cType == 'assistant-stream/abandoned') {
        _flushBuffers();
        final reqTurnId = data['turnId']?.toString();
        var idx = (reqTurnId != null && reqTurnId.isNotEmpty)
            ? _turns.indexWhere((t) => t.turnId == reqTurnId)
            : -1;
        if (idx < 0 && _turns.isNotEmpty && _turns.last.isStreaming) {
          idx = _turns.length - 1;
        }
        if (idx < 0) continue;
        final cur = _turns[idx];
        var nextSteps = cur.steps;
        var droppedReason = false;
        if (cur.steps.isNotEmpty && cur.steps.last is ReasoningStep) {
          final lastReason = cur.steps.last as ReasoningStep;
          if (_reasoningStartedAtMs.containsKey(lastReason.id) || _uncommittedReasoningId == lastReason.id) {
            _reasoningStartedAtMs.remove(lastReason.id);
            if (_uncommittedReasoningId == lastReason.id) _uncommittedReasoningId = null;
            nextSteps = List<NormalizedStep>.unmodifiable(
              cur.steps.sublist(0, cur.steps.length - 1),
            );
            droppedReason = true;
          }
        }
        if (cur.assistantText.isNotEmpty || droppedReason) {
          _turns[idx] = cur.copyWith(
            assistantText: '',
            steps: nextSteps,
          );
          _invalidateCache();
          changed = true;
        }
        continue;
      }
      if (cType == 'assistant-stream/error') {
        _flushBuffers();
        final errObj = rawChunk['error'];
        String? errCode = rawChunk['code']?.toString();
        String errMsg = text;
        if (errObj is Map<String, dynamic>) {
          errCode ??= errObj['code']?.toString();
          final m = (errObj['message'] ?? errObj['detail'] ?? errObj['error'])?.toString() ?? '';
          if (m.isNotEmpty) errMsg = m;
        } else if (errMsg.isEmpty && errObj != null && errObj != false) {
          errMsg = errObj.toString();
        }
        if (errMsg.isEmpty) errMsg = '模型响应流异常';
        final idx = _ensureActiveTurnIndex(data['turnId']?.toString(), eventSeq);
        final cur = _turns[idx];
        final label = (errCode != null && errCode.isNotEmpty) ? '[$errCode] $errMsg' : errMsg;
        final nextSteps = List<NormalizedStep>.of(cur.steps);
        if (!nextSteps.any((s) => s is NoticeStep && s.level == 'error' && s.text == label)) {
          nextSteps.add(NoticeStep(level: 'error', text: label));
        }
        _turns[idx] = cur.copyWith(
          seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
          steps: List.unmodifiable(nextSteps),
          errorCode: (errCode != null && errCode.isNotEmpty) ? errCode : cur.errorCode,
          errorMessage: errMsg,
        );
        _invalidateCache();
        changed = true;
        continue;
      }
      if (cType == 'turn/start') {
        final explicitDataTid = data['turnId']?.toString();
        final tid = (explicitDataTid != null && explicitDataTid.startsWith('steer-'))
            ? explicitDataTid
            : (rawChunk['turn'] != null
                ? 'turn-${rawChunk['turn']}'
                : (explicitDataTid ?? 'turn-$fallbackIdSeq'));
        if (_isStaleReplayForFinalizedTurn(tid, eventSeq)) {
          continue;
        }
        _flushBuffers();
        if (_turns.isNotEmpty &&
            _turns.last.isStreaming &&
            _turns.last.isSteer &&
            !tid.startsWith('steer-')) {
          // Mid-turn steer step start carrying parent turn's `turn-N`: keep streaming under `steer-*`!
          final prev = _turns.last;
          _turns[_turns.length - 1] = prev.copyWith(
            seqEnd: eventSeq > prev.seqEnd ? eventSeq : prev.seqEnd,
          );
          _invalidateCache();
          changed = true;
          continue;
        }
        final existingIdx = _turns.indexWhere((t) => t.turnId == tid);
        if (existingIdx >= 0) {
          _turns[existingIdx] = _turns[existingIdx].copyWith(
            status: 'streaming',
            seqEnd: eventSeq > _turns[existingIdx].seqEnd ? eventSeq : _turns[existingIdx].seqEnd,
          );
        } else {
          final optIdx = _findOptimisticStreamingTurnIndex();
          if (optIdx >= 0) {
            final prev = _turns[optIdx];
            _turns[optIdx] = NormalizedTurn(
              turnId: tid,
              stableKey: prev.stableKey,
              assistantMessageId: prev.assistantMessageId,
              seqStart: eventSeq > 0 ? eventSeq : prev.seqStart,
              seqEnd: eventSeq > prev.seqEnd ? eventSeq : prev.seqEnd,
              status: 'streaming',
              userMessage: prev.userMessage,
              steps: prev.steps,
              assistantText: prev.assistantText,
              deliverables: prev.deliverables,
              usage: prev.usage,
            );
          } else if (_turns.isNotEmpty &&
              _turns.last.userMessage != null &&
              _turns.last.assistantText.isEmpty &&
              _turns.last.steps.isEmpty) {
            final prev = _turns.last;
            final keepSteerId = prev.isSteer && !tid.startsWith('steer-');
            _turns[_turns.length - 1] = NormalizedTurn(
              turnId: keepSteerId ? prev.turnId : tid,
              stableKey: prev.stableKey,
              assistantMessageId: prev.assistantMessageId,
              seqStart: prev.seqStart,
              seqEnd: eventSeq > prev.seqEnd ? eventSeq : prev.seqEnd,
              status: 'streaming',
              isSteer: prev.isSteer,
              userMessage: prev.userMessage,
              steps: prev.steps,
              assistantText: prev.assistantText,
              deliverables: prev.deliverables,
              usage: prev.usage,
            );
          } else if (_turns.isNotEmpty &&
              _turns.last.isStreaming &&
              _turns.last.isSteer &&
              !tid.startsWith('steer-')) {
            // Mid-turn steer step start carrying the parent turn's `turn-N` label:
            // keep streaming under the active `steer-*` turn instead of closing it!
            final prev = _turns.last;
            _turns[_turns.length - 1] = prev.copyWith(
              seqEnd: eventSeq > prev.seqEnd ? eventSeq : prev.seqEnd,
            );
          } else {
            // Close any previously unclosed streaming turn (and settle running tools) before starting a new server turn.
            for (var i = 0; i < _turns.length; i++) {
              if (_turns[i].isStreaming && _turns[i].turnId != tid) {
                final settledSteps = _turns[i]
                    .steps
                    .map((s) => s is ToolStep && s.status == 'running' ? s.copyWith(status: 'ok') : s)
                    .toList(growable: false);
                _turns[i] = _turns[i].copyWith(status: 'completed', steps: settledSteps);
              }
            }
            _ensureActiveTurnIndex(tid, eventSeq);
          }
        }
        _invalidateCache();
        changed = true;
      } else if (cType.contains('reason') || cType.contains('think')) {
        if (text.isEmpty) continue;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) continue;
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _appendReasoningText(idx, rawChunk['id']?.toString(), text, eventSeq);
        changed = true;
      } else if (cType.contains('text')) {
        if (text.isEmpty) continue;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) continue;
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _appendAssistantText(idx, text, eventSeq);
        changed = true;
      } else if (cType.contains('tool')) {
        final callId = (rawChunk['callId'] ?? rawChunk['id'] ?? '').toString();
        final name = (rawChunk['name'] ?? '').toString();
        final isToolOutputChunk = cType.contains('output') ||
            cType == 'tool.delta' ||
            cType == 'tool-delta' ||
            cType == 'tool_output';
        final toolOutputText = isToolOutputChunk
            ? (text.isNotEmpty ? text : (rawChunk['output']?.toString() ?? ''))
            : '';
        if (callId.isEmpty && name.isEmpty && toolOutputText.isEmpty) continue;
        final targetTurnId = data['turnId']?.toString();
        if (_isStaleReplayForFinalizedTurn(targetTurnId, eventSeq)) continue;
        if (isToolOutputChunk && toolOutputText.isNotEmpty) {
          final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
          final effId = callId.isNotEmpty
              ? callId
              : _resolveFallbackRunningToolCallId(idx, fallbackIdSeq);
          _appendToolOutput(idx, effId, name.isEmpty ? 'tool' : name, toolOutputText, eventSeq);
          changed = true;
          continue;
        }
        _flushBuffers();
        final idx = _ensureActiveTurnIndex(targetTurnId, eventSeq);
        _finalizeOpenReasoningSteps(idx);
        final cur = _turns[idx];
        final steps = List<NormalizedStep>.of(cur.steps);
        var nextAssistantText = cur.assistantText;
        if (nextAssistantText.trim().isNotEmpty) {
          final narr = nextAssistantText.trim();
          final preview = narr.split('\n').first;
          steps.add(ReasoningStep(
            id: 'narration-$fallbackIdSeq-${steps.length}',
            role: 'prose',
            text: narr,
            collapsedPreview: preview.length > 160 ? '${preview.substring(0, 159)}…' : preview,
          ));
          nextAssistantText = '';
        }
        final resolvedName = name.isEmpty ? 'tool' : name;
        String effId = callId;
        if (effId.isEmpty) {
          if (steps.isNotEmpty && steps.last is ToolStep) {
            final tail = steps.last as ToolStep;
            if (tail.status == 'running' && tail.name == resolvedName) {
              effId = tail.callId;
            }
          }
          if (effId.isEmpty) effId = 'call-$fallbackIdSeq';
        }
        _toolStartedAtMs.putIfAbsent(effId, () => DateTime.now().millisecondsSinceEpoch);
        final existIdx = steps.indexWhere((s) => s is ToolStep && s.callId == effId);
        if (existIdx < 0) {
          steps.add(ToolStep(
            callId: effId,
            name: resolvedName,
            title: resolvedName,
            status: 'running',
          ));
          _turns[idx] = cur.copyWith(
            status: 'streaming',
            seqEnd: eventSeq > cur.seqEnd ? eventSeq : cur.seqEnd,
            steps: List.unmodifiable(steps),
            assistantText: nextAssistantText,
          );
          _invalidateCache();
          changed = true;
        } else if (nextAssistantText != cur.assistantText) {
          _turns[idx] = cur.copyWith(
            steps: List.unmodifiable(steps),
            assistantText: nextAssistantText,
          );
          _invalidateCache();
          changed = true;
        }
      }
    }
    return changed;
  }

  static void _mergeSteps(List<NormalizedStep> target, List<NormalizedStep> incoming) {
    for (final s in incoming) {
      if (s is ToolStep) {
        final ti = target.indexWhere((x) => x is ToolStep && x.callId == s.callId);
        if (ti >= 0) {
          final prev = target[ti] as ToolStep;
          final keepDur = s.durationMs ?? prev.durationMs;
          final keepSub = (s.subagentSessionId != null && s.subagentSessionId!.isNotEmpty)
              ? s.subagentSessionId
              : prev.subagentSessionId;
          final keepImages = s.images.isNotEmpty ? s.images : prev.images;
          target[ti] = (keepDur != s.durationMs ||
                  keepSub != s.subagentSessionId ||
                  !identical(keepImages, s.images))
              ? s.copyWith(
                  durationMs: keepDur,
                  subagentSessionId: keepSub,
                  images: keepImages,
                )
              : s;
        } else {
          target.add(s);
        }
      } else if (s is ReasoningStep) {
        final ri = _findMatchingReasoningIndex(target, s);
        if (ri >= 0) {
          final prev = target[ri] as ReasoningStep;
          final keepId = prev.id.isNotEmpty ? prev.id : s.id;
          final keepRole = s.role ?? prev.role;
          final keepDuration = s.durationMs ?? prev.durationMs;
          final keepTranslation = s.translatedText ?? prev.translatedText;
          target[ri] = (keepId != s.id ||
                  keepRole != s.role ||
                  keepDuration != s.durationMs ||
                  keepTranslation != s.translatedText)
              ? ReasoningStep(
                  id: keepId,
                  role: keepRole,
                  text: s.text,
                  collapsedPreview: s.collapsedPreview,
                  translatedText: keepTranslation,
                  durationMs: keepDuration,
                )
              : s;
        } else {
          target.add(s);
        }
      } else if (s is ActionCardStep) {
        final ai = target.indexWhere((x) => x is ActionCardStep && x.id == s.id);
        if (ai >= 0) {
          target[ai] = s;
        } else {
          target.add(s);
        }
      } else if (s is NoticeStep) {
        if (!target.any((x) => x is NoticeStep && x.level == s.level && x.text == s.text)) {
          target.add(s);
        }
      } else {
        target.add(s);
      }
    }
  }

  static int _findMatchingReasoningIndex(List<NormalizedStep> steps, ReasoningStep incoming) {
    final byId = steps.indexWhere((x) => x is ReasoningStep && x.id == incoming.id);
    if (byId >= 0) return byId;
    final incIsNarration = incoming.isIntermediateProse;
    final incTrim = incoming.text.trim();
    // Pass 1: exact or prefix content match across the turn (handles persisted `assistant/message`
    // arriving AFTER `tool-call-delta` already appended a trailing ToolStep).
    if (incTrim.isNotEmpty) {
      for (int i = steps.length - 1; i >= 0; i--) {
        final s = steps[i];
        if (s is ReasoningStep && s.isIntermediateProse == incIsNarration) {
          final curTrim = s.text.trim();
          if (curTrim.isNotEmpty &&
              (curTrim == incTrim || incTrim.startsWith(curTrim) || curTrim.startsWith(incTrim))) {
            return i;
          }
        }
      }
    }
    // Pass 2: fallback only against an empty trailing reasoning placeholder before any tool call.
    for (int i = steps.length - 1; i >= 0; i--) {
      final s = steps[i];
      if (s is ReasoningStep && s.isIntermediateProse == incIsNarration) {
        final curTrim = s.text.trim();
        if (curTrim.isEmpty || incTrim.isEmpty) return i;
        break;
      }
      if (!incIsNarration && s is ToolStep) break;
    }
    return -1;
  }

  static final RegExp _trailingAttachmentTagRe = RegExp(
    r'(?:\s*\[(?:附件|Attachment|附件已上传)\s*[:：][^\]]*\])+\s*$',
    caseSensitive: false,
  );

  static String _stripTrailingAttachmentTags(String s) =>
      s.replaceFirst(_trailingAttachmentTagRe, '').trim();

  static bool _userTextsMatch(String optTrim, String snapTrim) {
    if (optTrim == snapTrim) return true;
    if (optTrim.isEmpty || snapTrim.isEmpty) return false;
    final cleanOpt = _stripTrailingAttachmentTags(optTrim);
    final cleanSnap = _stripTrailingAttachmentTags(snapTrim);
    if (cleanOpt.isEmpty || cleanSnap.isEmpty) return false;
    if (cleanOpt == cleanSnap) return true;
    // Server may prepend `[引用文件: ...]` / `[引用会话: ...]` / `@file:...` / `@session:...` lines
    // or append `\n[附件: ...]` descriptors.
    if (cleanSnap.endsWith(cleanOpt) || cleanOpt.endsWith(cleanSnap)) return true;
    final normOpt = cleanOpt.replaceAll(RegExp(r'\s+'), ' ');
    final normSnap = cleanSnap.replaceAll(RegExp(r'\s+'), ' ');
    return normSnap == normOpt ||
        normSnap.endsWith(normOpt) ||
        normOpt.endsWith(normSnap);
  }

  static bool _shouldClearPromotedNarration(NormalizedTurn cur, NormalizedTurn snap) {
    final promotedSteps = snap.steps
        .whereType<ReasoningStep>()
        .where((s) => s.isIntermediateProse && s.text.trim().isNotEmpty)
        .toList(growable: false);
    if (promotedSteps.isEmpty) return false;
    final curTrim = cur.assistantText.trim();
    if (curTrim.isEmpty) return snap.assistantText.isEmpty;
    return promotedSteps.any((s) {
      final p = s.text.trim();
      return p == curTrim || p.startsWith(curTrim) || curTrim.startsWith(p);
    });
  }

  void _pruneFinishedToolStartTimes(List<NormalizedStep> steps) {
    if (_toolStartedAtMs.isEmpty) return;
    for (final s in steps) {
      if (s is ToolStep && s.status != 'running') {
        _toolStartedAtMs.remove(s.callId);
      }
    }
  }

  bool _mergeNormalizedTurn(NormalizedTurn snap, int eventSeq) {
    final effSeq = eventSeq > 0 ? eventSeq : snap.seqEnd;
    final idx = _turns.indexWhere((t) => t.turnId == snap.turnId);
    if (idx >= 0) {
      final cur = _turns[idx];
      final promotedNarration = _shouldClearPromotedNarration(cur, snap);
      final mergedSteps = List<NormalizedStep>.of(cur.steps);
      _mergeSteps(mergedSteps, snap.steps);
      _pruneFinishedToolStartTimes(mergedSteps);
      final nextStatus = (snap.status == 'error' || snap.status == 'cancelled')
          ? snap.status
          : (cur.isStreaming ? 'streaming' : snap.status);
      final settledToolStatus = nextStatus == 'cancelled'
          ? 'cancelled'
          : (nextStatus == 'error' ? 'error' : 'ok');
      final settledMergedSteps = nextStatus == 'streaming'
          ? mergedSteps
          : mergedSteps
              .map((s) {
                if (s is ToolStep && s.status == 'running') {
                  _toolStartedAtMs.remove(s.callId);
                  return s.copyWith(status: settledToolStatus);
                }
                if (s is ReasoningStep && !s.isIntermediateProse && s.collapsedPreview.isEmpty) {
                  return s.copyWith(collapsedPreview: _previewLine(s.text));
                }
                return s;
              })
              .toList(growable: false);
      var nextAssistantText = promotedNarration
          ? snap.assistantText
          : (snap.assistantText.length >= cur.assistantText.length
              ? snap.assistantText
              : cur.assistantText);
      var finalSteps = settledMergedSteps;
      if (nextStatus != 'streaming' && nextAssistantText.trim().isEmpty) {
        final copy = List<NormalizedStep>.of(settledMergedSteps);
        for (var i = copy.length - 1; i >= 0; i--) {
          final s = copy[i];
          if (s is ReasoningStep && s.isIntermediateProse && s.text.trim().isNotEmpty) {
            nextAssistantText = s.text;
            copy.removeAt(i);
            finalSteps = copy;
            break;
          }
        }
      }
      _turns[idx] = cur.copyWith(
        assistantMessageId: snap.assistantMessageId ?? cur.assistantMessageId,
        seqEnd: effSeq > cur.seqEnd ? effSeq : cur.seqEnd,
        status: nextStatus,
        isSteer: cur.isSteer || snap.isSteer,
        userMessage: _mergeUserMessages(cur.userMessage, snap.userMessage),
        steps: List.unmodifiable(finalSteps),
        assistantText: nextAssistantText,
        usage: snap.usage ?? cur.usage,
        deliverables: snap.deliverables.isNotEmpty ? snap.deliverables : cur.deliverables,
        errorCode: snap.errorCode ?? cur.errorCode,
        errorMessage: snap.errorMessage ?? cur.errorMessage,
      );
      if (nextStatus != 'streaming') {
        _finalizeOpenReasoningSteps(idx);
        if (idx == _turns.length - 1) {
          _uncommittedReasoningId = null;
        }
      }
      _invalidateCache();
      return true;
    }
    if (_turns.isNotEmpty && _turns.last.isStreaming) {
      final cur = _turns.last;
      final canFoldIntoLast = !snap.isSteer && (cur.turnId.startsWith('client-turn-') || snap.turnId.isEmpty);
      if (canFoldIntoLast) {
        final promotedNarration = _shouldClearPromotedNarration(cur, snap);
        final mergedSteps = List<NormalizedStep>.of(cur.steps);
        _mergeSteps(mergedSteps, snap.steps);
        _pruneFinishedToolStartTimes(mergedSteps);
        final adoptedTurnId =
            cur.turnId.startsWith('client-turn-') && snap.turnId.isNotEmpty
                ? snap.turnId
                : cur.turnId;
        final nextStatus = (snap.status == 'error' || snap.status == 'cancelled')
            ? snap.status
            : 'streaming';
        final nextAssistantText = promotedNarration
            ? snap.assistantText
            : (snap.assistantText.isNotEmpty && snap.assistantText.length >= cur.assistantText.length
                ? snap.assistantText
                : cur.assistantText);
        final settledMergedSteps = nextStatus == 'streaming'
            ? mergedSteps
            : mergedSteps
                .map((s) => s is ToolStep && s.status == 'running'
                    ? s.copyWith(status: nextStatus == 'error' ? 'error' : 'ok')
                    : s)
                .toList(growable: false);
        _turns[_turns.length - 1] = NormalizedTurn(
          turnId: adoptedTurnId,
          stableKey: cur.stableKey,
          assistantMessageId: snap.assistantMessageId ?? cur.assistantMessageId,
          seqStart: cur.seqStart > 0 ? cur.seqStart : snap.seqStart,
          seqEnd: effSeq > cur.seqEnd ? effSeq : cur.seqEnd,
          status: nextStatus,
          isSteer: cur.isSteer || snap.isSteer,
          userMessage: _mergeUserMessages(cur.userMessage, snap.userMessage),
          steps: List.unmodifiable(settledMergedSteps),
          assistantText: nextAssistantText,
          deliverables: snap.deliverables.isNotEmpty ? snap.deliverables : cur.deliverables,
          usage: snap.usage ?? cur.usage,
          errorCode: snap.errorCode ?? cur.errorCode,
          errorMessage: snap.errorMessage ?? cur.errorMessage,
        );
        _invalidateCache();
        return true;
      }
      // A distinct new server turn (including a mid-turn steer segment!) arrived before the prior
      // streaming turn's turn.completed! Settle the prior turn cleanly instead of overwriting.
      if (snap.userMessage != null) {
        _finalizeOpenReasoningSteps(_turns.length - 1);
        final settledPrevSteps = _turns[_turns.length - 1]
            .steps
            .map((s) => s is ToolStep && s.status == 'running' ? s.copyWith(status: 'ok') : s)
            .toList(growable: false);
        _turns[_turns.length - 1] = _turns[_turns.length - 1].copyWith(
          status: 'completed',
          steps: List.unmodifiable(settledPrevSteps),
        );
      }
    }
    _pruneFinishedToolStartTimes(snap.steps);
    _turns.add(snap);
    _invalidateCache();
    return true;
  }

  /// Merges local optimistic and server-normalized user messages so server-computed
  /// `maskedRanges` & `references` always enrich optimistic bubbles without dropping
  /// local text, attachments, or timestamps — while never letting a mid-turn steer
  /// `user/message` (with a distinct server ID) overwrite the turn's original prompt!
  static NormalizedUserMessage? _mergeUserMessages(
    NormalizedUserMessage? local,
    NormalizedUserMessage? server,
  ) {
    if (local == null) return server;
    if (server == null) return local;
    final localIsConfirmedServerId = local.id.isNotEmpty &&
        !local.id.startsWith('u-client') &&
        !local.id.startsWith('client-') &&
        !local.id.startsWith('local-') &&
        !local.id.startsWith('opt-') &&
        !local.id.startsWith('u-opt-');
    if (localIsConfirmedServerId &&
        server.id.isNotEmpty &&
        server.id != local.id &&
        local.text.trim() != server.text.trim()) {
      return local;
    }
    final mergedMasks = server.maskedRanges.isNotEmpty
        ? server.maskedRanges
        : local.maskedRanges;
    final mergedRefs = server.references.isNotEmpty
        ? server.references
        : local.references;
    final mergedAtts = _mergeAttachmentLists(local.attachments, server.attachments);
    final mergedText = server.text.isNotEmpty ? server.text : local.text;
    final mergedId = server.id.isNotEmpty ? server.id : local.id;
    final mergedCreatedAt = server.createdAt ?? local.createdAt;
    if (identical(mergedMasks, local.maskedRanges) &&
        identical(mergedRefs, local.references) &&
        identical(mergedAtts, local.attachments) &&
        mergedText == local.text &&
        mergedId == local.id &&
        mergedCreatedAt == local.createdAt) {
      return local;
    }
    return NormalizedUserMessage(
      id: mergedId,
      text: mergedText,
      attachments: mergedAtts,
      references: mergedRefs,
      maskedRanges: mergedMasks,
      createdAt: mergedCreatedAt,
    );
  }

  /// Preserve local live image/file preview bytes when the server echoes back
  /// persisted attachment metadata `{ attachmentId, mediaType, bytes: <size> }`.
  static List<Map<String, dynamic>> _mergeAttachmentLists(
    List<Map<String, dynamic>> local,
    List<Map<String, dynamic>> server,
  ) {
    if (server.isEmpty) return local;
    if (local.isEmpty) return server;
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < server.length; i++) {
      final srv = server[i];
      if (srv['bytes'] is List<int> || srv['previewBytes'] is List<int>) {
        out.add(srv);
        continue;
      }
      final srvId = (srv['attachmentId'] ?? srv['receiptId'] ?? srv['id'] ?? '').toString();
      final srvName = (srv['name'] ?? srv['filename'] ?? '').toString();
      Map<String, dynamic>? match;
      for (final loc in local) {
        final locId = (loc['attachmentId'] ?? loc['receiptId'] ?? loc['id'] ?? '').toString();
        final locName = (loc['name'] ?? loc['filename'] ?? '').toString();
        if (srvId.isNotEmpty && locId == srvId) {
          match = loc;
          break;
        }
        if (srvName.isNotEmpty && locName == srvName) {
          match = loc;
          break;
        }
      }
      if (match == null && i < local.length && server.length == local.length) {
        match = local[i];
      }
      final locBytes = match?['bytes'];
      final locPreview = match?['previewBytes'];
      final locData = match?['data'] ?? match?['base64'];
      if (locBytes is List<int> || locPreview is List<int> || (locData is String && locData.isNotEmpty)) {
        out.add({
          ...srv,
          if (srv['size'] == null && srv['bytes'] is num) 'size': srv['bytes'],
          if (locBytes is List<int>) 'previewBytes': locBytes,
          if (locPreview is List<int>) 'previewBytes': locPreview,
          if (locData is String && locData.isNotEmpty && srv['data'] == null) 'data': locData,
        });
      } else {
        out.add(srv);
      }
    }
    return List.unmodifiable(out);
  }

  int _findOptimisticStreamingTurnIndex() {
    if (_turns.isEmpty) return -1;
    final last = _turns.last;
    if (last.isStreaming &&
        (last.turnId.startsWith('client-turn-') ||
            (last.assistantText.isEmpty && last.steps.isEmpty))) {
      return _turns.length - 1;
    }
    return -1;
  }

  bool _isStaleReplayForFinalizedTurn(String? turnId, int eventSeq) {
    if (eventSeq <= 0 || turnId == null || turnId.isEmpty) return false;
    final idx = _turns.lastIndexWhere((t) => t.turnId == turnId);
    if (idx < 0) return false;
    final existing = _turns[idx];
    return !existing.isStreaming && eventSeq <= existing.seqEnd;
  }

  int _ensureActiveTurnIndex(String? turnId, int seq) {
    if (turnId != null && turnId.isNotEmpty) {
      if (_turns.isNotEmpty && _turns.last.turnId == turnId) {
        return _turns.length - 1;
      }
      final idx = _turns.lastIndexWhere((t) => t.turnId == turnId);
      if (idx >= 0) return idx;
    }
    if (_turns.isNotEmpty && _turns.last.isStreaming) {
      return _turns.length - 1;
    }
    _turns.add(NormalizedTurn(
      turnId: (turnId != null && turnId.isNotEmpty) ? turnId : 'turn-$seq',
      seqStart: seq,
      seqEnd: seq,
      status: 'streaming',
    ));
    return _turns.length - 1;
  }

  static bool _stepsEquivalent(List<NormalizedStep> a, List<NormalizedStep> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (identical(x, y)) continue;
      if (x.runtimeType != y.runtimeType) return false;
      if (x is ToolStep && y is ToolStep) {
        if (x.callId != y.callId ||
            x.name != y.name ||
            x.title != y.title ||
            x.status != y.status ||
            x.summary != y.summary ||
            x.hasFullOutput != y.hasFullOutput ||
            x.durationMs != y.durationMs ||
            x.subagentSessionId != y.subagentSessionId ||
            x.images.length != y.images.length) {
          return false;
        }
      } else if (x is ReasoningStep && y is ReasoningStep) {
        if (x.id != y.id ||
            x.role != y.role ||
            x.text.length != y.text.length ||
            x.text != y.text ||
            x.translatedText != y.translatedText ||
            x.durationMs != y.durationMs) {
          return false;
        }
      } else if (x is NoticeStep && y is NoticeStep) {
        if (x.level != y.level || x.text != y.text) return false;
      } else if (x is ActionCardStep && y is ActionCardStep) {
        if (x.id != y.id || x.viewId != y.viewId || !_deepValueEquals(x.sdui, y.sdui)) return false;
      }
    }
    return true;
  }

  static bool _usageEquivalent(TurnUsage? a, TurnUsage? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.inputTokens == b.inputTokens &&
        a.outputTokens == b.outputTokens &&
        a.cacheReadTokens == b.cacheReadTokens &&
        a.cacheWriteTokens == b.cacheWriteTokens &&
        a.cost == b.cost &&
        a.durationMs == b.durationMs;
  }

  static bool _deliverablesEquivalent(
    List<Map<String, dynamic>> a,
    List<Map<String, dynamic>> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepValueEquals(a[i], b[i])) return false;
    }
    return true;
  }

  static bool _deepValueEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key) || !_deepValueEquals(entry.value, b[entry.key])) {
          return false;
        }
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepValueEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// Public wrapper so HTTP bundle reconciliation preserves local previewBytes & references.
  static NormalizedUserMessage? mergeUserMessages(
    NormalizedUserMessage? local,
    NormalizedUserMessage? server,
  ) =>
      _mergeUserMessages(local, server);

  /// Public wrapper so HTTP bundle reconciliation preserves step durations, IDs, & translations.
  static List<NormalizedStep> preserveStepMetadata(
    List<NormalizedStep> prevSteps,
    List<NormalizedStep> nextSteps,
  ) =>
      _preserveStepDurations(prevSteps, nextSteps);

  static List<NormalizedStep> _preserveStepDurations(
    List<NormalizedStep> prevSteps,
    List<NormalizedStep> nextSteps,
  ) {
    if (prevSteps.isEmpty || nextSteps.isEmpty) return nextSteps;
    List<NormalizedStep>? out;
    for (var i = 0; i < nextSteps.length; i++) {
      final s = nextSteps[i];
      if (s is ReasoningStep) {
        final matchIdx = _findMatchingReasoningIndex(prevSteps, s);
        if (matchIdx >= 0) {
          final prev = prevSteps[matchIdx] as ReasoningStep;
          final keepId = prev.id.isNotEmpty ? prev.id : s.id;
          final keepRole = s.role ?? prev.role;
          final keepDuration = s.durationMs ?? prev.durationMs;
          final keepTranslation = s.translatedText ?? prev.translatedText;
          if (keepId != s.id ||
              keepRole != s.role ||
              keepDuration != s.durationMs ||
              keepTranslation != s.translatedText) {
            out ??= List<NormalizedStep>.of(nextSteps);
            out[i] = ReasoningStep(
              id: keepId,
              role: keepRole,
              text: s.text,
              collapsedPreview: s.collapsedPreview,
              translatedText: keepTranslation,
              durationMs: keepDuration,
            );
          }
        }
      } else if (s is ToolStep) {
        final matchIdx = prevSteps.indexWhere((x) => x is ToolStep && x.callId == s.callId);
        if (matchIdx >= 0) {
          final prev = prevSteps[matchIdx] as ToolStep;
          final keepDur = s.durationMs ?? prev.durationMs;
          final keepHasFull = s.hasFullOutput || prev.hasFullOutput;
          final keepSub = (s.subagentSessionId != null && s.subagentSessionId!.isNotEmpty)
              ? s.subagentSessionId
              : prev.subagentSessionId;
          final keepImages = s.images.isNotEmpty ? s.images : prev.images;
          if (keepDur != s.durationMs ||
              keepHasFull != s.hasFullOutput ||
              keepSub != s.subagentSessionId ||
              !identical(keepImages, s.images)) {
            out ??= List<NormalizedStep>.of(nextSteps);
            out[i] = s.copyWith(
              durationMs: keepDur,
              hasFullOutput: keepHasFull,
              subagentSessionId: keepSub,
              images: keepImages,
            );
          }
        }
      }
    }
    return out == null ? nextSteps : List.unmodifiable(out);
  }

  static bool _needsPreviewUpdate(String prevText, String prevPreview) {
    // `_previewLine` scans at most the trailing 512 chars in O(1), so always keep the collapsed
    // preview fresh even when long reasoning streams exceed 4096 chars.
    return true;
  }

  static String _previewLine(String text, {int maxChars = 160}) {
    if (text.isEmpty) return '';
    // O(1) backward scan on ONLY the trailing 512 chars — zero RegExp compilation or full-string split!
    var end = text.length;
    final floor = end > 512 ? end - 512 : 0;
    while (end > floor && text.codeUnitAt(end - 1) <= 32) {
      end--;
    }
    if (end <= floor) {
      final trimmed = text.trim();
      if (trimmed.isEmpty) return '';
      return trimmed.length > maxChars ? '${trimmed.substring(0, maxChars - 1)}…' : trimmed;
    }
    var scanEnd = end;
    while (scanEnd > floor) {
      final nl = text.lastIndexOf('\n', scanEnd - 1);
      final lineStart = (nl < floor) ? floor : nl + 1;
      final candidate = text.substring(lineStart, scanEnd).trim();
      if (candidate.isNotEmpty) {
        return candidate.length > maxChars ? '${candidate.substring(0, maxChars - 1)}…' : candidate;
      }
      if (nl <= floor) break;
      scanEnd = nl;
    }
    final fallback = text.substring(floor, end).trim();
    return fallback.length > maxChars ? '${fallback.substring(0, maxChars - 1)}…' : fallback;
  }
}
