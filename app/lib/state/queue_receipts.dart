import 'dart:async';

/// An in-memory witness for one queue/steer POST. Never key by message text,
/// expose provisional IDs as server items, or persist private receipts.
typedef QueueReceiptKey = ({
  String host,
  String session,
  bool temporary,
  String id
});

final class QueueReceipt {
  QueueReceipt._(this.key, this._ledger);

  final QueueReceiptKey key;
  final QueueReceiptLedger _ledger;
  int? warningId;
  bool ownsDraft = true;
  bool _accepted = false;
  bool get accepted => _accepted;
  void Function()? _listener;

  // Only the live, untouched rollback may receive a late acknowledgement.
  // Do not retain an editor through navigation, disposal, or private exit.
  void onLateAcceptance(void Function() listener) {
    if (identical(_ledger._pending[key], this)) _listener = listener;
  }

  void detach() {
    _listener = null;
    if (identical(_ledger._pending[key], this)) _ledger._pending.remove(key);
  }

  void _accept() {
    _accepted = true;
    final notify = _listener;
    detach();
    // A server snapshot can still be assembling its state update. Never
    // mutate editor/attachments inside the snapshot reducer.
    if (notify != null) scheduleMicrotask(notify);
  }
}

final class QueueReceiptLedger {
  final _pending = <QueueReceiptKey, QueueReceipt>{};

  QueueReceipt start(QueueReceiptKey key) {
    // Bound uncertain book-keeping even for callers without a live editor.
    if (_pending.length >= 32) _pending.values.first.detach();
    return _pending[key] = QueueReceipt._(key, this);
  }

  Iterable<String> probes(String host, String session) sync* {
    for (final key in _pending.keys) {
      if (!key.temporary && key.host == host && key.session == session) {
        yield key.id;
      }
    }
  }

  void draftChanged(String host, String? session) {
    for (final receipt in _pending.values) {
      if (receipt.key.host == host && receipt.key.session == session) {
        receipt.ownsDraft = false;
      }
    }
  }

  void confirm(QueueReceiptKey key) => _pending[key]?._accept();

  void forgetOrdinarySessions(String host, Set<String> sessions) => _forgetWhere(
      (key) => !key.temporary && key.host == host && sessions.contains(key.session));

  void clear({bool temporaryOnly = false, String? host}) => _forgetWhere(
      (key) => (!temporaryOnly || key.temporary) && (host == null || key.host == host));

  void _forgetWhere(bool Function(QueueReceiptKey) matches) {
    for (final entry in _pending.values.toList(growable: false)) {
      if (matches(entry.key)) entry.detach();
    }
  }
}
