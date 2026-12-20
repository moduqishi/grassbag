import 'dart:async';

/// Adaptive millisecond backoff curve shared by Dart-side local container
/// readiness polling and health probes.
///
/// Mirrors the native Android (`RuntimeController.kt`) and iOS
/// (`IosRuntimeController.swift`) fast-probe schedule so early readiness is
/// detected within 25–100ms instead of burning 500–1500ms on fixed sleeps.
class LocalRuntimeAdaptiveBackoff {
  const LocalRuntimeAdaptiveBackoff._();

  static const List<Duration> schedule = <Duration>[
    Duration(milliseconds: 25),
    Duration(milliseconds: 50),
    Duration(milliseconds: 75),
    Duration(milliseconds: 100),
    Duration(milliseconds: 150),
    Duration(milliseconds: 200),
    Duration(milliseconds: 275),
    Duration(milliseconds: 350),
  ];

  static Duration delayForAttempt(int attempt) {
    if (attempt <= 0) return schedule.first;
    if (attempt >= schedule.length) return schedule.last;
    return schedule[attempt];
  }
}

class LocalRuntimeReadinessResult<T> {
  const LocalRuntimeReadinessResult({
    required this.ready,
    required this.value,
    required this.attempts,
    required this.elapsed,
  });

  final bool ready;
  final T? value;
  final int attempts;
  final Duration elapsed;
}

/// Event-driven + adaptive millisecond readiness poller for local container /
/// DSH engine startup. Wakes immediately when [wakeupSignal] emits instead of
/// waiting for the current backoff timer to expire.
class LocalRuntimeReadinessPoller {
  const LocalRuntimeReadinessPoller({
    this.sleep = _defaultSleep,
  });

  final Future<void> Function(Duration duration) sleep;

  static Future<void> _defaultSleep(Duration duration) =>
      Future<void>.delayed(duration);

  Future<LocalRuntimeReadinessResult<T>> pollUntilReady<T>({
    required Future<T?> Function(int attempt) probe,
    required Duration timeout,
    Stream<void>? wakeupSignal,
    bool Function()? shouldAbort,
  }) async {
    final sw = Stopwatch()..start();
    var attempts = 0;
    var signalSeq = 0;
    Completer<void>? activeWaiter;
    StreamSubscription<void>? wakeupSub;

    if (wakeupSignal != null) {
      wakeupSub = wakeupSignal.listen(
        (_) {
          signalSeq += 1;
          final waiter = activeWaiter;
          if (waiter != null && !waiter.isCompleted) {
            waiter.complete();
          }
        },
        onError: (_) {},
        cancelOnError: false,
      );
    }

    try {
      while (sw.elapsed < timeout) {
        if (shouldAbort != null && shouldAbort()) {
          sw.stop();
          return LocalRuntimeReadinessResult<T>(
            ready: false,
            value: null,
            attempts: attempts,
            elapsed: sw.elapsed,
          );
        }

        final seqBeforeProbe = signalSeq;
        final value = await probe(attempts);
        attempts += 1;
        if (value != null) {
          sw.stop();
          return LocalRuntimeReadinessResult<T>(
            ready: true,
            value: value,
            attempts: attempts,
            elapsed: sw.elapsed,
          );
        }

        final remaining = timeout - sw.elapsed;
        if (remaining <= Duration.zero) {
          break;
        }
        // If a wakeup signal arrived while `probe()` was in flight, re-probe immediately!
        if (signalSeq != seqBeforeProbe) {
          continue;
        }
        final desired = LocalRuntimeAdaptiveBackoff.delayForAttempt(attempts - 1);
        final waitDuration = desired < remaining ? desired : remaining;
        if (wakeupSignal == null) {
          await sleep(waitDuration);
        } else {
          final completer = Completer<void>();
          activeWaiter = completer;
          unawaited(
            sleep(waitDuration).then((_) {
              if (!completer.isCompleted) {
                completer.complete();
              }
            }),
          );
          await completer.future;
          if (identical(activeWaiter, completer)) {
            activeWaiter = null;
          }
        }
      }
    } finally {
      await wakeupSub?.cancel();
    }

    sw.stop();
    return LocalRuntimeReadinessResult<T>(
      ready: false,
      value: null,
      attempts: attempts,
      elapsed: sw.elapsed,
    );
  }
}

/// Coalesces concurrent local engine startup / health-check calls into a single
/// in-flight Future so parallel startup callers do not issue redundant native
/// MethodChannel round-trips.
class LocalRuntimeStartCoalescer<T> {
  Future<T>? _inFlight;

  bool get isInFlight => _inFlight != null;

  Future<T> run(Future<T> Function() action) {
    final existing = _inFlight;
    if (existing != null) {
      return existing;
    }
    final future = action();
    _inFlight = future;
    future.whenComplete(() {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    });
    return future;
  }
}
