import 'dart:convert';

import 'models.dart';

/// A question whose foreground wait ended. Answering creates a new reply;
/// dismissing the card is local only. Never restore one from a transcript.
final class DeferredQuestion extends PendingInteraction {
  DeferredQuestion._(String session, String call, List<Map<String, dynamic>> questions)
      : super(
          id: 'deferred-${base64Url.encode(utf8.encode(jsonEncode([session, call])))}',
          kind: 'user_questions',
          sessionId: session,
          payload: Map.unmodifiable({'callId': call, 'questions': questions}),
        );

  bool matchesRequest(PendingInteraction other) {
    if (other.kind != kind || (other.sessionId ?? other.payload['sessionId']) != sessionId) return false;
    final wait = other.payload['wait'];
    final call = (wait is Map ? wait['callId'] : null) ?? other.payload['callId'];
    return call == payload['callId'];
  }
}

extension QuestionRecovery on TurnsPage {
  /// Null means the connector cannot verify the question AND queue state.
  /// No answer is sent or timer claimed by reading this snapshot.
  ({int sequence, List<DeferredQuestion> items})? get deferredQuestions {
    final page = projections;
    final sequence = page?['asOfSeq'];
    final values = page?['values'];
    if (sessionId.trim().isEmpty ||
        sequence is! int ||
        sequence < 0 ||
        values is! Map ||
        page?['kind'] == 'cached' ||
        (page?['sessionId'] ?? sessionId) != sessionId) return null;
    final view = values['userQuestions'];
    final inbox = values['inbox'];
    if (view is! Map || inbox is! Map) return null;
    final active = view['active'];
    final settled = view['settled'];
    if (active is! List || settled is! List) return null;
    final excluded = <String>{};
    for (final item in settled) {
      if (item is! Map || item['callId'] is! String) return null;
      excluded.add(item['callId'] as String);
    }
    for (final target in ['next-step', 'next-turn']) {
      final messages = inbox[target];
      if (messages is! List) return null;
      for (final message in messages) {
        if (message is! Map || message['source'] is! Map) return null;
        final source = message['source'] as Map;
        if (source['kind'] == 'user-question-reply') {
          if (source['callId'] is! String) return null;
          excluded.add(source['callId'] as String);
        }
      }
    }
    final items = <DeferredQuestion>[];
    final seen = <String>{};
    for (final call in active) {
      if (call is! Map) return null;
      final id = call['callId'];
      if (id is! String || id.trim().isEmpty || !seen.add(id)) return null;
      if (call['state'] != 'continued' || excluded.contains(id)) continue;
      if (call.keys.any((key) => !const {'callId', 'state', 'questions'}.contains(key))) continue;
      final questions = _ordinaryQuestions(call['questions']);
      if (questions != null) items.add(DeferredQuestion._(sessionId, id, questions));
    }
    return (sequence: sequence, items: List<DeferredQuestion>.unmodifiable(items));
  }
}

// Whitelist the data-only question schema. Never reinterpret an approval,
// plan review, malformed choice or ambiguous answer ID as a free-form question.
List<Map<String, dynamic>>? _ordinaryQuestions(Object? raw) {
  if (raw is! List || raw.isEmpty) return null;
  final seen = <String>{};
  final result = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is! Map ||
        item.keys.any(
            (key) => !const {'id', 'question', 'detail', 'header', 'multiSelect', 'options'}.contains(key)))
      return null;
    final id = item['id'];
    final prompt = item['question'];
    if (id is! String ||
        id.trim().isEmpty ||
        !seen.add(id) ||
        prompt is! String ||
        prompt.trim().isEmpty ||
        (item.containsKey('header') && item['header'] is! String) ||
        (item.containsKey('detail') && item['detail'] is! String) ||
        (item.containsKey('multiSelect') && item['multiSelect'] is! bool)) return null;
    final copy = Map<String, dynamic>.from(item);
    if (item.containsKey('options')) {
      final options = item['options'];
      if (options is! List) return null;
      final choices = <Map<String, dynamic>>[];
      final labels = <String>{};
      for (final option in options) {
        if (option is! Map || option.keys.any((key) => !const {'label', 'description'}.contains(key)))
          return null;
        final label = option['label'];
        if (label is! String ||
            label.isEmpty ||
            label.trim() != label ||
            !labels.add(label) ||
            (option.containsKey('description') && option['description'] is! String)) return null;
        choices.add(Map<String, dynamic>.unmodifiable(option));
      }
      copy['options'] = List.unmodifiable(choices);
    }
    result.add(Map.unmodifiable(copy));
  }
  return List.unmodifiable(result);
}
