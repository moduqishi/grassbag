import 'package:flutter/foundation.dart';

typedef DraftScope = (String hostId, String sessionKey);

/// A one-shot write right for an ordinary draft. A new edit supersedes the
/// previous right, even if its bytes are identical. No text or URLs are kept.
final class DraftWrite {
  DraftWrite._(this._ledger, this.scope);

  final DraftSaveStatus _ledger;
  final DraftScope scope;

  bool get current => _ledger.owns(this);

  bool finish() {
    if (!current) return false;
    _ledger._writers.remove(scope);
    return true;
  }
}

/// Acknowledgements for *ordinary* draft edits. No text, attachments, editor
/// state or temporary session data belongs in this ledger. Successful typing
/// and saves are silent: only a change to a visible failure wakes a listener.
class DraftSaveStatus extends ChangeNotifier {
  int _revision = 0;
  final _pending = <DraftScope, int>{};
  final _failed = <DraftScope>{};
  final _retrying = <DraftScope>{};

  // Separate from disk batches: a successful save must not consume the
  // right of an outstanding POST or the debounce of the next keystroke.
  final _writers = <DraftScope, DraftWrite>{};

  DraftWrite claim(DraftScope scope) => _writers[scope] = DraftWrite._(this, scope);
  bool hasWriter(DraftScope scope) => _writers.containsKey(scope);
  bool owns(DraftWrite writer) => identical(_writers[writer.scope], writer);
  void supersede(DraftScope scope) => _writers.remove(scope);

  void edited(DraftScope scope) {
    supersede(scope);
    _pending[scope] = ++_revision;
  }

  void forget(DraftScope scope) {
    supersede(scope);
    _pending.remove(scope);
    _failed.remove(scope);
    _retrying.remove(scope);
  }

  void forgetHost(String hostId) {
    _writers.removeWhere((scope, _) => scope.$1 == hostId);
    for (final scope in _pending.keys.where((s) => s.$1 == hostId).toList()) {
      forget(scope);
    }
  }

  @override
  void dispose() {
    _writers.clear();
    super.dispose();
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
