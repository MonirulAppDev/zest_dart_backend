import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';

/// Delay progression algorithm used by [RetryPolicy] between failed attempts.
enum BackoffStrategy {
  /// Always waits `initialDelay` (clamped to `maxDelay`).
  fixed,

  /// Increases delay linearly (`initialDelay * attempt`, clamped to `maxDelay`).
  linear,

  /// Increases delay exponentially (`initialDelay * pow(backoffMultiplier, attempt - 1)`,
  /// clamped to `maxDelay`).
  exponential,
}

/// Exception thrown when [RetryPolicy.execute] exhausts all allowed attempts
/// without succeeding.
///
/// Extends [ZestException] with HTTP status `503 Service Unavailable` by
/// default so Zest error middleware serializes downstream transient outages
/// cleanly.
@immutable
class RetryExhaustedException extends ZestException {
  /// Creates a [RetryExhaustedException].
  RetryExhaustedException({
    required this.attempts,
    required this.lastError,
    this.lastStackTrace,
    super.statusCode = HttpStatus.serviceUnavailable,
    super.code = 'RETRY_EXHAUSTED',
    String? message,
    Map<String, dynamic>? details,
  }) : super(
          message: message ??
              'Operation failed after $attempts '
                  'attempt${attempts == 1 ? '' : 's'}.',
          cause: lastError,
          details: <String, dynamic>{
            if (details != null) ...details,
            'attempts': attempts,
          },
        );

  /// Total number of execution attempts performed before giving up.
  final int attempts;

  /// Underlying error raised by the final attempt.
  final Object lastError;

  /// Stack trace associated with [lastError], if captured.
  final StackTrace? lastStackTrace;
}

/// Composable retry policy with configurable backoff, bounded jitter, and
/// selective error matching (`retryIf`).
class RetryPolicy {
  /// Creates a [RetryPolicy].
  ///
  /// - [maxAttempts]: Total execution attempts including the initial call
  ///   (defaults to `3`, must be `>= 1`).
  /// - [initialDelay]: Delay before the first retry (defaults to `100ms`).
  /// - [maxDelay]: Upper bound for any computed backoff delay (defaults to `5s`).
  /// - [backoffMultiplier]: Multiplier for exponential growth (defaults to
  ///   `2.0`).
  /// - [jitterFactor]: Symmetric random jitter ratio in `0.0..1.0` applied on
  ///   top of the backoff delay while staying within `0..maxDelay`.
  /// - [backoffStrategy]: Delay progression formula (defaults to
  ///   [BackoffStrategy.exponential]).
  /// - [retryIf]: Optional predicate filtering which errors trigger retries;
  ///   when `false`, the error is rethrown immediately without further retries.
  /// - [errorMapper]: Optional factory customizing the exception thrown once
  ///   all attempts are exhausted (defaults to [RetryExhaustedException]).
  /// - [random]: Optional [Random] generator for deterministic jitter testing.
  RetryPolicy({
    this.maxAttempts = 3,
    this.initialDelay = const Duration(milliseconds: 100),
    this.maxDelay = const Duration(seconds: 5),
    this.backoffMultiplier = 2.0,
    this.jitterFactor = 0.0,
    this.backoffStrategy = BackoffStrategy.exponential,
    this.retryIf,
    this.errorMapper,
    Random? random,
  }) : _random = random ?? Random() {
    if (maxAttempts < 1) {
      throw ArgumentError.value(
        maxAttempts,
        'maxAttempts',
        'maxAttempts must be at least 1.',
      );
    }
    if (initialDelay.isNegative) {
      throw ArgumentError.value(
        initialDelay,
        'initialDelay',
        'initialDelay cannot be negative.',
      );
    }
    if (maxDelay.isNegative) {
      throw ArgumentError.value(
        maxDelay,
        'maxDelay',
        'maxDelay cannot be negative.',
      );
    }
    if (!backoffMultiplier.isFinite || backoffMultiplier < 0) {
      throw ArgumentError.value(
        backoffMultiplier,
        'backoffMultiplier',
        'backoffMultiplier must be finite and non-negative.',
      );
    }
    if (!jitterFactor.isFinite || jitterFactor < 0.0 || jitterFactor > 1.0) {
      throw ArgumentError.value(
        jitterFactor,
        'jitterFactor',
        'jitterFactor must be between 0.0 and 1.0.',
      );
    }
  }

  /// Maximum total attempts (`1` initial attempt + up to `maxAttempts - 1`
  /// retries).
  final int maxAttempts;

  /// Base delay applied before the first retry attempt.
  final Duration initialDelay;

  /// Maximum allowed wait duration between retry attempts.
  final Duration maxDelay;

  /// Exponential multiplier applied across consecutive retries.
  final double backoffMultiplier;

  /// Jitter factor between `0.0` (no jitter) and `1.0`.
  final double jitterFactor;

  /// Backoff progression strategy used across retry attempts.
  final BackoffStrategy backoffStrategy;

  /// Optional predicate deciding whether a thrown error should be retried.
  final bool Function(Object error)? retryIf;

  /// Optional mapper converting the final failure into a custom exception when
  /// retries are exhausted.
  final Object Function(Object lastError, int attempts)? errorMapper;

  final Random _random;

  /// Computes the delay before the next retry after failure number [attempt]
  /// (`1`-indexed).
  Duration computeDelay(int attempt) {
    if (attempt < 1) {
      throw ArgumentError.value(attempt, 'attempt', 'attempt must be >= 1.');
    }

    final baseUs = initialDelay.inMicroseconds.toDouble();
    final maxUs = maxDelay.inMicroseconds.toDouble();
    if (baseUs <= 0 || maxUs <= 0) {
      return Duration.zero;
    }

    final double rawUs;
    switch (backoffStrategy) {
      case BackoffStrategy.fixed:
        rawUs = baseUs;
      case BackoffStrategy.linear:
        rawUs = baseUs * attempt;
      case BackoffStrategy.exponential:
        rawUs = baseUs * pow(backoffMultiplier, attempt - 1);
    }

    var clampedUs = (!rawUs.isFinite || rawUs > maxUs) ? maxUs : rawUs;
    if (jitterFactor > 0.0) {
      final variance = (_random.nextDouble() * 2.0 - 1.0) * jitterFactor;
      clampedUs = (clampedUs * (1.0 + variance)).clamp(0.0, maxUs);
    }

    return Duration(microseconds: clampedUs.round());
  }

  /// Executes [action], retrying transient failures according to this policy.
  ///
  /// When a failure satisfies [retryIf] (or [retryIf] is `null`) and remaining
  /// attempts remain, invokes optional [onRetry] and sleeps for `nextDelay`
  /// before retrying. Throws [RetryExhaustedException] (or [errorMapper] output)
  /// once [maxAttempts] are exhausted, or rethrows immediately if [retryIf]
  /// returns `false`.
  Future<T> execute<T>(
    FutureOr<T> Function() action, {
    void Function(int attempt, Object error, Duration nextDelay)? onRetry,
  }) async {
    for (var attempt = 1;; attempt++) {
      try {
        return await Future<T>.sync(action);
      } catch (error, stackTrace) {
        final predicate = retryIf;
        if (predicate != null && !predicate(error)) {
          Error.throwWithStackTrace(error, stackTrace);
        }

        if (attempt >= maxAttempts) {
          final mapper = errorMapper;
          if (mapper != null) {
            Error.throwWithStackTrace(mapper(error, attempt), stackTrace);
          }
          Error.throwWithStackTrace(
            RetryExhaustedException(
              attempts: attempt,
              lastError: error,
              lastStackTrace: stackTrace,
            ),
            stackTrace,
          );
        }

        final nextDelay = computeDelay(attempt);
        onRetry?.call(attempt, error, nextDelay);
        if (nextDelay > Duration.zero) {
          await Future<void>.delayed(nextDelay);
        }
      }
    }
  }
}
