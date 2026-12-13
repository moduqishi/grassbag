import 'package:gbridge_client/gbridge_client.dart';

/// Both supported transports index session grants by (sessionId, tool).
/// They do not limit them to the path or parameters of the displayed request.
String? sessionApprovalTool(PendingInteraction? request) {
  if (request == null ||
      request.kind != 'approval' ||
      request.id.isEmpty ||
      (request.sessionId?.trim() ?? '').isEmpty) {
    return null;
  }
  final p = request.payload;
  // The two transports use opposite precedence for tool and toolName.
  final tools = <String>{
    for (final key in ['tool', 'toolName'])
      if (p[key] != null) p[key].toString().trim().toLowerCase(),
  };
  if (tools.isEmpty && p['name'] != null) {
    tools.add(p['name'].toString().trim().toLowerCase());
  }
  if (tools.length != 1) return null;
  final tool = tools.single;
  if (tool.isEmpty || tool == '*' || tool.startsWith('phone_')) return null;
  final args = p['args'] ?? p['arguments'] ?? p['input'];
  for (final command in [
    p['command'],
    p['cmd'],
    if (args is Map) ...[args['command'], args['cmd']],
  ]) {
    if (command != null && approvalRequiresOneOff(command.toString())) {
      return null;
    }
  }
  return tool;
}

bool approvalRequiresOneOff(String command) =>
    command.trimLeft().toLowerCase().startsWith('phone_') ||
    _dangerCmdPattern.hasMatch(command);

final RegExp _dangerCmdPattern = RegExp(
  r'(^|\s)(rm\s+-[a-zA-Z]*[rf]|sudo\s|mkfs|dd\s+if=|shutdown|reboot|chmod\s+777|drop\s+table|truncate\s+table|git\s+reset\s+--hard|git\s+push\s+.*(?:-f|--force)\b)|(?:curl|wget)\s+[^|\n]*\|\s*(?:ba)?sh\b',
  caseSensitive: false,
);
