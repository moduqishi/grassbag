import 'package:flutter/foundation.dart';

typedef DraftScope = (String hostId, String sessionKey);

/// Acknowledgements for *ordinary* draft edits. No text, attachments, editor
/// state or temporary session data belongs in this ledger. Successful typing
/// and saves are silent: only a change to a visible failure wakes a listener.
class DraftSaveStatus extends ChangeNotifier {
  int _revision = 0;
  final _pending = <DraftScope, int>{};
  final _failed = <DraftScope>{};
  final _retrying = <DraftScope>{};

  void edited(DraftScope scope) {
    _pending[scope] = ++_revision;
  }

  void forget(DraftScope scope) {
    _pending.remove(scope);
    _failed.remove(scope);
    _retrying.remove(scope);
  }

  void forgetHost(String hostId) {
    for (final scope in _pending.keys.where((s) => s.$1 == hostId).toList()) {
      forget(scope);
    }
  }

  Map<DraftScope, int> snapshot() => Map.of(_pending);

  bool failed(DraftScope scope) => _failed.contains(scope);
  bool retrying(DraftScope scope) => _retrying.contains(scope);

  bool beginRetry(DraftScope scope) {
    if (!_failed.contains(scope) || !_retrying.add(scope)) return false;
    notifyListeners();
    return true;
  }

  void complete(Map<DraftScope, int> batch, {required bool saved}) {
    var changed = false;
    for (final entry in batch.entries) {
      final scope = entry.key;
      if (_pending[scope] != entry.value) continue;
      if (_retrying.remove(scope)) changed = true;
      if (saved) {
        _pending.remove(scope);
        if (_failed.remove(scope)) changed = true;
      } else if (_failed.add(scope)) {
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }
}
