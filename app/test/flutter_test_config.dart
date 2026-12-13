import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/loopback_http.dart';

/// Flutter can install its mock client as the binding starts. Reassert the
/// loopback boundary before fixture setup, including for non-widget tests.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  HttpOverrides.global = LoopbackHttpOverrides();
  setUp(() => HttpOverrides.global = LoopbackHttpOverrides());
  await testMain();
}
