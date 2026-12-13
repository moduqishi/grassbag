import 'package:flutter/foundation.dart';
import 'package:gbridge_client/gbridge_client.dart' show TurnsPage;

@immutable
class PendingOutboxItem {
  const PendingOutboxItem({
    required this.id,
    required this.hostId,
    required this.sessionId,
    required this.text,
    this.mode = 'auto',
    this.status = 'unsent',
    this.errorMessage,
    this.updatedAtMs = 0,
  });

  factory PendingOutboxItem.fromMap(Map<String, dynamic> map) {
    return PendingOutboxItem(
      id: map['id']?.toString() ?? '',
      hostId: map['hostId']?.toString() ?? '',
      sessionId: map['sessionId']?.toString() ?? '',
      text: map['text']?.toString() ?? '',
      mode: map['mode']?.toString() ?? 'auto',
      status: map['status']?.toString() ?? 'unsent',
      errorMessage: map['errorMessage']?.toString(),
      updatedAtMs: int.tryParse(map['updatedAtMs']?.toString() ?? '') ?? 0,
    );
  }

  final String id;
  final String hostId;
  final String sessionId;
  final String text;
  final String mode;
  final String status;
  final String? errorMessage;
  final int updatedAtMs;

  bool get needsReview => status != 'sending' && status != 'restored';
  bool belongsTo(String host, String session) =>
      hostId == host && sessionId == session;

  Map<String, dynamic> toMap() => {
        'id': id,
        'hostId': hostId,
        'sessionId': sessionId,
        'text': text,
        'mode': mode,
        'status': status,
        'updatedAtMs': updatedAtMs,
        if (errorMessage != null && errorMessage!.isNotEmpty)
          'errorMessage': errorMessage,
      };

  PendingOutboxItem withStatus(String next, {String? error}) =>
      PendingOutboxItem(
        id: id,
        hostId: hostId,
        sessionId: sessionId,
        text: text,
        mode: mode,
        updatedAtMs: updatedAtMs,
        status: next,
        errorMessage: error ?? errorMessage,
      );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PendingOutboxItem &&
        other.id == id &&
        other.hostId == hostId &&
        other.sessionId == sessionId &&
        other.text == text &&
        other.mode == mode &&
        other.status == status &&
        other.errorMessage == errorMessage &&
        other.updatedAtMs == updatedAtMs;
  }

  @override
  int get hashCode => Object.hash(
      id, hostId, sessionId, text, mode, status, errorMessage, updatedAtMs);
}

/// Ordinary messages only. This ledger never initiates a send, changes the
/// selected chat or touches disk. Mutable transport maps do not escape it.
final class ChatOutbox {
  static const maxEntries = 30;
  final _items = <String, PendingOutboxItem>{};
  List<PendingOutboxItem> get items => List.unmodifiable(_items.values);
  List<Map<String, dynamic>> snapshot() =>
      [for (final item in _items.values) item.toMap()];

  void record(PendingOutboxItem item) {
    if (item.id.isEmpty || item.hostId.isEmpty || item.text.trim().isEmpty) {
      return;
    }
    _items.remove(item.id);
    _items[item.id] = item;
    if (_items.length > maxEntries) _items.remove(_items.keys.first);
  }

  bool remove(String id) => _items.remove(id) != null;

  bool removeSessions(String hostId, Set<String> ids) {
    final before = _items.length;
    _items.removeWhere(
        (_, entry) => entry.hostId == hostId && ids.contains(entry.sessionId));
    return _items.length != before;
  }

  // The original pending record owns its scope. A late exception cannot move
  // it to a different host or recreate dismissed, purged or confirmed data.
  bool fail(String id, String hostId, String sessionId, String error) {
    final item = _items[id];
    if (item == null ||
        !item.belongsTo(hostId, sessionId) ||
        item.status != 'sending') {
      return false;
    }
    _items[id] = item.withStatus('failed', error: error);
    return true;
  }

  /// A crashed process has no live POST. Keep its unresolved send reviewable,
  /// but never retry it merely because a new controller started.
  bool hydrate(List<Map<String, dynamic>> saved) {
    final newer = items;
    var dirty = false;
    for (final row in saved) {
      final item = PendingOutboxItem.fromMap(row);
      if (_items.containsKey(item.id)) continue;
      if (item.status == 'sending') {
        record(item.withStatus('failed', error: '上次发送状态不明，请核对对话后再决定是否重发'));
        dirty = true;
      } else {
        record(item);
      }
    }
    for (final local in newer) {
      record(local);
    }
    return dirty || newer.isNotEmpty || _items.length != saved.length;
  }

  // Boot-deferred and offline-only drafts were never submitted to this host.
  // Only opaque IDs minted for actual sends are eligible for a receipt probe.
  static final _attempt = RegExp(r'^client-turn-[0-9]+-[a-zA-Z0-9]+-[0-9]+$');
  Set<String> probes(String host, String session) => {
        for (final e in _items.values)
          if (e.belongsTo(host, session) &&
              (e.status == 'failed' || e.status == 'restored') &&
              e.errorMessage != 'host_offline' &&
              e.id.length <= 128 &&
              _attempt.hasMatch(e.id))
            e.id,
      };

  /// Reconcile *only* a raw server page in its original scope. Locally merged
  /// optimistic bubbles, text similarity and a missing page are not receipts.
  /// A live POST still owns its eventual completion. Restore at most one
  /// unresolved entry without replacing an existing draft.
  ({bool changed, String? draft}) reconcile({
    required String hostId,
    required String sessionId,
    required TurnsPage page,
    required Set<String> probed,
    required String currentDraft,
  }) {
    if (_items.isEmpty ||
        hostId.isEmpty ||
        sessionId.isEmpty ||
        page.sessionId != sessionId) {
      return (changed: false, draft: null);
    }
    final accepted = {
      ...page.acceptedRequestIds.where(probed.contains),
      for (final turn in page.turns) turn.turnId,
    };
    var changed = false;
    String? draft;
    var slotFilled = currentDraft.isNotEmpty;
    for (final item in items) {
      if (!item.belongsTo(hostId, sessionId) || item.status == 'sending') {
        continue;
      }
      if (accepted.contains(item.id)) {
        remove(item.id);
        changed = true;
      } else if (!slotFilled && item.needsReview) {
        draft = item.text;
        _items[item.id] = item.withStatus('restored');
        slotFilled = true;
        changed = true;
      }
    }
    return (changed: changed, draft: draft);
  }
}
