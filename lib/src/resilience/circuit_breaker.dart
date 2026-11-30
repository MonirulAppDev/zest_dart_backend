import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';

/// Current execution state of a [CircuitBreaker].
enum CircuitState {
  /// Normal operation; calls flow through and failures are monitored.
  closed,

  /// Fast-fail state; calls are rejected without hitting the protected action
  /// until cooldown elapses.
  open,

  /// Trial state entered after cooldown elapses; permits bounded probe calls to
  /// test downstream recovery.
  halfOpen,
}

/// Exception thrown when a [CircuitBreaker] is in [CircuitState.open] (or
/// half-open probe capacity is saturated) and no `fallback` was supplied.
///
/// Extends [ZestException] with HTTP status `503 Service Unavailable`.
@immutable
class CircuitOpenException extends ZestException {
  /// Creates a [CircuitOpenException].
  CircuitOpenException({
    this.circuitName,
    this.openedAt,
    this.retryAfter,
    super.statusCode = HttpStatus.serviceUnavailable,
    super.code = 'CIRCUIT_OPEN',
    String? message,
    Map<String, dynamic>? details,
  }) : super(
          message: message ??
              (circuitName == null
                  ? 'Circuit breaker is open; service temporarily unavailable.'
                  : 'Circuit breaker "$circuitName" is open; service temporarily unavailable.'),
          details: _buildDetails(
            circuitName: circuitName,
            openedAt: openedAt,
            retryAfter: retryAfter,
            extra: details,
          ),
        );

  /// Optional name identifying the tripping [CircuitBreaker].
  final String? circuitName;

  /// Timestamp when the breaker entered [CircuitState.open], if available.
  final DateTime? openedAt;

  /// Estimated remaining cooldown before the breaker transitions to
  /// [CircuitState.halfOpen], if applicable.
  final Duration? retryAfter;

  static Map<String, dynamic>? _buildDetails({
    String? circuitName,
    DateTime? openedAt,
    Duration? retryAfter,
    Map<String, dynamic>? extra,
  }) {
    if (circuitName == null &&
        openedAt == null &&
        retryAfter == null &&
        extra == null) {
      return null;
    }
    return <String, dynamic>{
      if (extra != null) ...extra,
      if (circuitName != null) 'circuit': circuitName,
      if (openedAt != null) 'openedAt': openedAt.toIso8601String(),
      if (retryAfter != null) 'retryAfterMs': retryAfter.inMilliseconds,
    };
  }
}

/// Resilience4j-style circuit breaker shielding services from cascading
/// downstream failures via [CircuitState.closed], [CircuitState.open], and
/// [CircuitState.halfOpen] state transitions.
class CircuitBreaker {
  /// Creates a [CircuitBreaker].
  ///
  /// - [name]: Optional identifier included in diagnostics and
  ///   [CircuitOpenException] payloads.
  /// - [failureThreshold]: Number of recorded failures (consecutive by default,
  ///   or within [failureWindow] when configured) before tripping to
  ///   [CircuitState.open].
  /// - [successThresholdInHalfOpen]: Consecutive successful probe calls in
  ///   [CircuitState.halfOpen] required to restore [CircuitState.closed].
  /// - [openDuration]: Cooldown period after opening before transitioning to
  ///   [CircuitState.halfOpen].
  /// - [failureWindow]: Optional sliding time window for failure counting; when
  ///   omitted (`null`), failures are counted consecutively and reset on any
  ///   success.
  /// - [recordFailureIf]: Optional predicate controlling which thrown errors
  ///   count toward opening/reopening the breaker (defaults to all errors).
  /// - [onStateChange]: Optional callback invoked on every state transition.
  /// - [clock]: Injectable time source (defaults to [DateTime.now]).
  CircuitBreaker({
    this.name,
    this.failureThreshold = 5,
    this.successThresholdInHalfOpen = 2,
    this.openDuration = const Duration(seconds: 30),
    this.failureWindow,
    this.recordFailureIf,
    this.onStateChange,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (failureThreshold < 1) {
      throw ArgumentError.value(
        failureThreshold,
        'failureThreshold',
        'failureThreshold must be at least 1.',
      );
    }
    if (successThresholdInHalfOpen < 1) {
      throw ArgumentError.value(
        successThresholdInHalfOpen,
        'successThresholdInHalfOpen',
        'successThresholdInHalfOpen must be at least 1.',
      );
    }
    if (openDuration.isNegative) {
      throw ArgumentError.value(
        openDuration,
        'openDuration',
        'openDuration cannot be negative.',
      );
    }
    if (failureWindow != null && failureWindow! <= Duration.zero) {
      throw ArgumentError.value(
        failureWindow,
        'failureWindow',
        'failureWindow must be greater than Duration.zero.',
      );
    }
  }

  /// Optional label identifying this breaker.
  final String? name;

  /// Number of failures required to transition from closed to open.
  final int failureThreshold;

  /// Consecutive successful probe calls required in half-open before closing.
  final int successThresholdInHalfOpen;

  /// Cooldown duration spent in [CircuitState.open] before allowing probes in
  /// [CircuitState.halfOpen].
  final Duration openDuration;

  /// Optional sliding time window for failure tracking (`null` = consecutive).
  final Duration? failureWindow;

  /// Optional predicate deciding whether a thrown error counts as a failure.
  final bool Function(Object error)? recordFailureIf;

  /// Optional listener notified on [CircuitState] transitions.
  final void Function(CircuitState from, CircuitState to)? onStateChange;

  final DateTime Function() _clock;
  final Queue<DateTime> _failureTimestamps = Queue<DateTime>();

  CircuitState _state = CircuitState.closed;
  int _failureCount = 0;
  int _halfOpenSuccessCount = 0;
  int _halfOpenInFlight = 0;
  DateTime? _openedAt;
  int _epoch = 0;

  /// Current [CircuitState] (automatically promotes `open -> halfOpen` once
  /// [openDuration] has elapsed).
  CircuitState get state {
    _transitionFromOpenIfElapsed();
    return _state;
  }

  /// Current recorded failure count (pruned to [failureWindow] if configured).
  int get failureCount {
    if (failureWindow != null && _state == CircuitState.closed) {
      _pruneWindow(_clock());
      _failureCount = _failureTimestamps.length;
    }
    return _failureCount;
  }

  /// Timestamp when this circuit entered [CircuitState.open], or `null` when
  /// closed/reset.
  DateTime? get openedAt {
    _transitionFromOpenIfElapsed();
    return _openedAt;
  }

  /// Number of consecutive probe successes recorded so far in
  /// [CircuitState.halfOpen].
  int get halfOpenSuccessCount => _halfOpenSuccessCount;

  /// Resets the breaker manually to [CircuitState.closed], clearing all failure
  /// counters and timers.
  void reset() {
    final prev = _state;
    _failureCount = 0;
    _halfOpenSuccessCount = 0;
    _halfOpenInFlight = 0;
    _openedAt = null;
    _failureTimestamps.clear();
    _state = CircuitState.closed;
    _epoch++;
    if (prev != CircuitState.closed) {
      onStateChange?.call(prev, CircuitState.closed);
    }
  }

  /// Executes [action] if permitted by the circuit state.
  ///
  /// When [CircuitState.open] (before [openDuration] elapses) or when half-open
  /// probe capacity is already saturated, [action] is skipped: [fallback] is
  /// invoked with a [CircuitOpenException] if provided, otherwise
  /// [CircuitOpenException] (`503`) is thrown.
  ///
  /// When [action] throws a recorded failure:
  /// - In [CircuitState.closed], increments [failureCount] and opens the
  ///   circuit if [failureThreshold] is reached.
  /// - In [CircuitState.halfOpen], immediately reopens the circuit.
  /// If [fallback] is provided, it receives the thrown error; otherwise the
  /// original error is rethrown with its stack trace.
  Future<T> execute<T>(
    FutureOr<T> Function() action, {
    FutureOr<T> Function(Object error)? fallback,
  }) async {
    _transitionFromOpenIfElapsed();

    if (_state == CircuitState.open) {
      final openError = CircuitOpenException(
        circuitName: name,
        openedAt: _openedAt,
        retryAfter: _remainingCooldown(),
      );
      if (fallback != null) {
        return Future<T>.sync(() => fallback(openError));
      }
      throw openError;
    }

    var enteredHalfOpen = false;
    if (_state == CircuitState.halfOpen) {
      if (_halfOpenInFlight >= successThresholdInHalfOpen) {
        final openError = CircuitOpenException(
          circuitName: name,
          openedAt: _openedAt,
          retryAfter: Duration.zero,
          message: name == null
              ? 'Circuit breaker is half-open with maximum concurrent probes active.'
              : 'Circuit breaker "$name" is half-open with maximum concurrent probes active.',
        );
        if (fallback != null) {
          return Future<T>.sync(() => fallback(openError));
        }
        throw openError;
      }
      _halfOpenInFlight++;
      enteredHalfOpen = true;
    }

    final callEpoch = _epoch;
    try {
      final result = await Future<T>.sync(action);
      _recordSuccess(callEpoch, enteredHalfOpen);
      return result;
    } catch (error, stackTrace) {
      _recordFailure(error, callEpoch, enteredHalfOpen);
      if (fallback != null) {
        return Future<T>.sync(() => fallback(error));
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  void _transitionFromOpenIfElapsed() {
    if (_state != CircuitState.open) {
      return;
    }
    final opened = _openedAt;
    if (opened == null) {
      return;
    }
    if (_clock().difference(opened) >= openDuration) {
      _halfOpenSuccessCount = 0;
      _halfOpenInFlight = 0;
      _transitionTo(CircuitState.halfOpen);
    }
  }

  Duration _remainingCooldown() {
    final opened = _openedAt;
    if (opened == null) {
      return Duration.zero;
    }
    final remaining = openDuration - _clock().difference(opened);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void _recordSuccess(int callEpoch, bool enteredHalfOpen) {
    if (enteredHalfOpen && _epoch == callEpoch && _halfOpenInFlight > 0) {
      _halfOpenInFlight--;
    }
    if (_epoch != callEpoch) {
      return;
    }

    if (_state == CircuitState.halfOpen) {
      _halfOpenSuccessCount++;
      if (_halfOpenSuccessCount >= successThresholdInHalfOpen) {
        _failureCount = 0;
        _halfOpenSuccessCount = 0;
        _halfOpenInFlight = 0;
        _openedAt = null;
        _failureTimestamps.clear();
        _transitionTo(CircuitState.closed);
      }
      return;
    }

    if (_state == CircuitState.closed && failureWindow == null) {
      _failureCount = 0;
    }
  }

  void _recordFailure(
    Object error,
    int callEpoch,
    bool enteredHalfOpen,
  ) {
    if (enteredHalfOpen && _epoch == callEpoch && _halfOpenInFlight > 0) {
      _halfOpenInFlight--;
    }

    final predicate = recordFailureIf;
    if (predicate != null && !predicate(error)) {
      return;
    }

    if (_epoch != callEpoch) {
      return;
    }

    final now = _clock();
    if (_state == CircuitState.halfOpen) {
      _openedAt = now;
      _halfOpenSuccessCount = 0;
      _halfOpenInFlight = 0;
      if (_failureCount < 1) {
        _failureCount = 1;
      }
      _transitionTo(CircuitState.open);
      return;
    }

    if (_state == CircuitState.closed) {
      if (failureWindow != null) {
        _pruneWindow(now);
        _failureTimestamps.addLast(now);
        _failureCount = _failureTimestamps.length;
      } else {
        _failureCount++;
      }

      if (_failureCount >= failureThreshold) {
        _openedAt = now;
        _halfOpenSuccessCount = 0;
        _halfOpenInFlight = 0;
        _transitionTo(CircuitState.open);
      }
    }
  }

  void _pruneWindow(DateTime now) {
    final window = failureWindow;
    if (window == null) {
      return;
    }
    final cutoff = now.subtract(window);
    while (_failureTimestamps.isNotEmpty &&
        _failureTimestamps.first.isBefore(cutoff)) {
      _failureTimestamps.removeFirst();
    }
  }

  void _transitionTo(CircuitState next) {
    final prev = _state;
    if (prev == next) {
      return;
    }
    _state = next;
    _epoch++;
    onStateChange?.call(prev, next);
  }
}
