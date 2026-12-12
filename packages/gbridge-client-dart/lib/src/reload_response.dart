import 'dart:convert';

/// A failure message or diagnostics may mention the reload token even after
/// DSH has accepted a prompt. Never use a substring as proof of rejection.
bool isPreDispatchReload(String text) {
  try {
    final response = jsonDecode(text);
    final error = response is Map ? response['error'] : null;
    return error is Map && error['code'] == 'gbridge/reloading';
  } on FormatException {
    return false;
  }
}
