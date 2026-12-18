import 'dart:io';

import 'package:gbridge_client/gbridge_client.dart' show NormalizedTurn, ToolStep;
import 'package:grassbag/state/phone_turn_ownership.dart';

/// Run from app: dart tool/android_phone_directory_completion_test.dart.
void main() {
  const list = ToolStep(
    callId: '1',
    name: 'phone_apps',
    title: '查询已安装应用',
    status: 'ok',
  );
  const open = ToolStep(
    callId: '2',
    name: 'phone_open',
    title: '打开应用',
    status: 'ok',
  );
  const read = NormalizedTurn(turnId: 'query', steps: [list]);
  const opened = NormalizedTurn(turnId: 'open', steps: [list, open]);

  final cases = <(String?, String?, NormalizedTurn?, bool)>[
    ('listing', null, read, false),
    ('listing', 'someone-else', read, false),
    ('control', 'control', null, true), // HUD event, no projected tool yet.
    ('control', null, opened, true),
    ('control', 'other-controller', opened, false),
    (null, 'someone-else', opened, false), // Never request end-all.
    ('text', 'someone-else', null, false),
  ];

  for (final (session, owner, turn, expected) in cases) {
    final actual = ownsPhoneControlTurn(
      sessionId: session,
      livePhoneSessionId: owner,
      turn: turn,
    );
    if (actual != expected) {
      throw StateError(
        'Unexpected phone ownership: $session ($owner, ${turn?.turnId})',
      );
    }
  }
  stdout.writeln('PASS: ${cases.length} phone-directory ownership checks');
}
