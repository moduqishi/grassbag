import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/local_runtime_poller.dart';

void main() {
  group('LocalRuntimeAdaptiveBackoff', () {
    test('returns brisk millisecond progression capped at 350ms', () {
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(0),
        const Duration(milliseconds: 25),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(1),
        const Duration(milliseconds: 50),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(2),
        const Duration(milliseconds: 75),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(3),
        const Duration(milliseconds: 100),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(7),
        const Duration(milliseconds: 350),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(99),
        const Duration(milliseconds: 350),
      );
      expect(
        LocalRuntimeAdaptiveBackoff.delayForAttempt(-3),
        const Duration(milliseconds: 25),
      );
    });
  });

  group('LocalRuntimeReadinessPoller', () {
    test('uses adaptive delays and returns immediately when probe succeeds', () async {
      final recordedSleeps = <Duration>[];
      final poller = LocalRuntimeReadinessPoller(
        sleep: (d) async {
          recordedSleeps.add(d);
        },
      );

      final result = await poller.pollUntilReady<String>(
        timeout: const Duration(seconds: 5),
        probe: (attempt) async => attempt == 3 ? 'ready-v1' : null,
      );

      expect(result.ready, isTrue);
      expect(result.value, 'ready-v1');
      expect(result.attempts, 4);
      expect(recordedSleeps, const <Duration>[
        Duration(milliseconds: 25),
        Duration(milliseconds: 50),
        Duration(milliseconds: 75),
      ]);
    });

    test('wakes immediately on wakeupSignal without waiting for backoff timer', () async {
      final wakeup = StreamController<void>.broadcast();
      addTearDown(wakeup.close);

      final poller = LocalRuntimeReadinessPoller(
        sleep: (d) => Future<void>.delayed(const Duration(seconds: 10)),
      );

      var attempts = 0;
      final future = poller.pollUntilReady<int>(
        timeout: const Duration(seconds: 5),
        wakeupSignal: wakeup.stream,
        probe: (attempt) async {
          attempts += 1;
          if (attempt == 0) {
            scheduleMicrotask(() => wakeup.add(null));
            return null;
          }
          return 13180;
        },
      );

      final result = await future.timeout(const Duration(milliseconds: 500));
      expect(result.ready, isTrue);
      expect(result.value, 13180);
      expect(attempts, 2);
    });

    test('aborts cleanly when shouldAbort becomes true', () async {
      var aborted = false;
      final poller = LocalRuntimeReadinessPoller(
        sleep: (_) async {
          aborted = true;
        },
      );

      final result = await poller.pollUntilReady<String>(
        timeout: const Duration(seconds: 5),
        shouldAbort: () => aborted,
        probe: (_) async => null,
      );

      expect(result.ready, isFalse);
      expect(result.value, isNull);
      expect(result.attempts, 1);
    });
  });

  group('LocalRuntimeStartCoalescer', () {
    test('coalesces concurrent callers into one invocation and clears after settle', () async {
      final coalescer = LocalRuntimeStartCoalescer<String>();
      var calls = 0;
      final gate = Completer<String>();

      final f1 = coalescer.run(() {
        calls += 1;
        return gate.future;
      });
      final f2 = coalescer.run(() {
        calls += 1;
        return Future<String>.value('should-not-run');
      });

      expect(coalescer.isInFlight, isTrue);
      expect(calls, 1);
      gate.complete('engine-ready');

      expect(await Future.wait([f1, f2]), ['engine-ready', 'engine-ready']);
      expect(coalescer.isInFlight, isFalse);

      final f3 = await coalescer.run(() async {
        calls += 1;
        return 'second-run';
      });
      expect(f3, 'second-run');
      expect(calls, 2);
    });
  });
}
