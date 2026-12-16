import 'package:gbridge_client/gbridge_client.dart' show NormalizedTurn, ToolStep;

/// A phone directory lookup isn't a control turn. A live HUD is evidence of
/// ownership only for the session reported by the native controller.
bool ownsPhoneControlTurn({
  required String? sessionId,
  required String? livePhoneSessionId,
  required NormalizedTurn? turn,
}) {
  if (sessionId == null) return false;
  if (livePhoneSessionId != null) return livePhoneSessionId == sessionId;
  return turn?.steps.whereType<ToolStep>().any((step) {
        final name = step.name.toLowerCase();
        return name.startsWith('phone_') && name != 'phone_apps';
      }) ??
      false;
}
