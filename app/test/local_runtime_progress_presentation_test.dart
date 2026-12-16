import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui/settings/local_runtime_progress.dart';

void main() {
  test('A/B update progress never marks the container as initializing', () {
    const captured = [
      ('upgrade_prepare', 30, 1),
      ('upgrade_npm', 48, 2), // first mirror, including the 30s wait tick
      ('upgrade_verify', 70, 3),
      ('upgrade_npm', 54, 2), // verification failed, install via the next source
      ('upgrade_verify', 70, 3),
      ('upgrade_switch', 82, 4),
    ];
    for (final (stage, progress, step) in captured) {
      expect(localCoreUpdateStep(stage), step);
      for (final engineStarting in [false, true]) {
        expect(localContainerIsInitializing(
          engineStarting: engineStarting, stage: stage, progress: progress,
        ), isFalse, reason: stage);
      }
    }
  });

  test('first-time initialization and terminal results are still separate', () {
    for (final (stage, progress, starting, initializing) in [
      ('rootfs', 34, false, true),
      ('engine', 61, false, true),
      ('engine_boot', 92, true, true),
      ('ready', 100, false, false),
      ('cancelled', 0, false, false),
      ('error', 0, false, false),
      ('', 0, true, true),
    ]) {
      expect(localCoreUpdateStep(stage), isNull);
      expect(localContainerIsInitializing(
        engineStarting: starting, stage: stage, progress: progress,
      ), initializing, reason: stage);
    }
  });
}
