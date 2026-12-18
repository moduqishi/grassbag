import 'dart:math' as math;

/// Decorrelated jittered exponential backoff for WebSocket reconnects.
///
/// Uses decorrelated jitter (`min(maxDelay, randomBetween(baseDelay, prevDelay * 3))`)
/// during active reconnect attempts so simultaneous mobile clients spread out after
/// an outage instead of reconnecting in lockstep.
///
/// When [slowPollAfterAttempts] is non-null, attempts at or beyond that threshold
/// transition into a jittered slow-poll band ([slowPollMinDelay]..[slowPollMaxDelay])
/// bounded by [maxDelay], keeping backgrounded devices self-healing without battery drain.
class ReconnectBackoff {
  ReconnectBackoff({
    this.baseDelay = const Duration(milliseconds: 500),
    this.maxDelay = const Duration(seconds: 30),
    this.slowPollAfterAttempts = 10,
    this.slowPollMinDelay = const Duration(seconds: 24),
    this.slowPollMaxDelay = const Duration(seconds: 30),
    math.Random? random,
  })  : assert(baseDelay > Duration.zero),
        assert(maxDelay >= baseDelay),
        _random = random ?? math.Random(),
        _lastDelayMs = baseDelay.inMilliseconds;

  final Duration baseDelay;
  final Duration maxDelay;
  final int? slowPollAfterAttempts;
  final Duration slowPollMinDelay;
  final Duration slowPollMaxDelay;
  final math.Random _random;

  int _attempt = 0;
  int _lastDelayMs;

  int get attempt => _attempt;
  Duration get lastDelay => Duration(milliseconds: _lastDelayMs);

  double _nextUnitDouble() {
    final value = _random.nextDouble();
    if (value.isNaN || value <= 0.0) return 0.0;
    if (value >= 1.0) return 1.0;
    return value;
  }

  /// Compute and advance to the next jittered reconnect delay.
  Duration nextDelay() {
    final baseMs = baseDelay.inMilliseconds;
    final capMs = maxDelay.inMilliseconds;
    final slowThreshold = slowPollAfterAttempts;
    final int delayMs;
    if (slowThreshold != null && _attempt >= slowThreshold) {
      final low = slowPollMinDelay.inMilliseconds.clamp(baseMs, capMs);
      final high = slowPollMaxDelay.inMilliseconds.clamp(low, capMs);
      delayMs = low + ((high - low) * _nextUnitDouble()).round();
    } else {
      final upper = math.min(capMs, math.max(baseMs, _lastDelayMs * 3));
      delayMs = baseMs + ((upper - baseMs) * _nextUnitDouble()).round();
    }
    _lastDelayMs = delayMs.clamp(baseMs, capMs);
    _attempt++;
    return Duration(milliseconds: _lastDelayMs);
  }

  /// Reset the backoff ladder immediately once a connection succeeds and
  /// delivers a valid welcome or first inbound frame.
  void reset() {
    _attempt = 0;
    _lastDelayMs = baseDelay.inMilliseconds;
  }
}
