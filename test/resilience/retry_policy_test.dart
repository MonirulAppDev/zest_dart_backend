import 'dart:math';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _TransientError implements Exception {
  const _TransientError(this.message);
  final String message;

  @override
  String toString() => 'TransientError: $message';
}

class _FatalError implements Exception {
  const _FatalError(this.message);
  final String message;

  @override
  String toString() => 'FatalError: $message';
}

void main() {
  group('RetryPolicy backoff calculations', () {
    test('computes fixed, linear, and exponential delays capped at maxDelay',
        () {
      final exp = RetryPolicy(
        initialDelay: const Duration(milliseconds: 100),
        maxDelay: const Duration(milliseconds: 350),
        backoffMultiplier: 2.0,
        backoffStrategy: BackoffStrategy.exponential,
      );
      expect(exp.computeDelay(1), equals(const Duration(milliseconds: 100)));
      expect(exp.computeDelay(2), equals(const Duration(milliseconds: 200)));
      expect(exp.computeDelay(3), equals(const Duration(milliseconds: 350)));
      // Large attempt count does not overflow to Infinity/UnsupportedError.
      expect(exp.computeDelay(200), equals(const Duration(milliseconds: 350)));

      final linear = RetryPolicy(
        initialDelay: const Duration(milliseconds: 50),
        maxDelay: const Duration(milliseconds: 120),
        backoffStrategy: BackoffStrategy.linear,
      );
      expect(linear.computeDelay(1), equals(const Duration(milliseconds: 50)));
      expect(linear.computeDelay(2), equals(const Duration(milliseconds: 100)));
      expect(linear.computeDelay(3), equals(const Duration(milliseconds: 120)));

      final fixed = RetryPolicy(
        initialDelay: const Duration(milliseconds: 75),
        maxDelay: const Duration(seconds: 1),
        backoffStrategy: BackoffStrategy.fixed,
      );
      expect(fixed.computeDelay(1), equals(const Duration(milliseconds: 75)));
      expect(fixed.computeDelay(4), equals(const Duration(milliseconds: 75)));
    });

    test('applies bounded jitter within [0, maxDelay]', () {
      final policy = RetryPolicy(
        initialDelay: const Duration(milliseconds: 100),
        maxDelay: const Duration(milliseconds: 150),
        jitterFactor: 0.5,
        random: Random(42),
      );

      final samples = <Duration>{
        for (var i = 0; i < 15; i++) policy.computeDelay(1),
      };
      expect(samples.length, greaterThan(1));
      for (final d in samples) {
        expect(d.inMilliseconds, greaterThanOrEqualTo(50));
        expect(d.inMilliseconds, lessThanOrEqualTo(150));
      }
    });

    test('validates constructor parameters', () {
      expect(() => RetryPolicy(maxAttempts: 0), throwsArgumentError);
      expect(
        () => RetryPolicy(initialDelay: const Duration(milliseconds: -1)),
        throwsArgumentError,
      );
      expect(
        () => RetryPolicy(maxDelay: const Duration(milliseconds: -1)),
        throwsArgumentError,
      );
      expect(() => RetryPolicy(backoffMultiplier: -1), throwsArgumentError);
      expect(() => RetryPolicy(jitterFactor: -0.1), throwsArgumentError);
      expect(() => RetryPolicy(jitterFactor: 1.1), throwsArgumentError);
    });
  });

  group('RetryPolicy execution', () {
    test('succeeds on retry after transient failures and reports onRetry',
        () async {
      final policy = RetryPolicy(
        maxAttempts: 4,
        initialDelay: const Duration(milliseconds: 5),
        maxDelay: const Duration(milliseconds: 50),
      );

      var attempts = 0;
      final retryEvents = <(int, Object, Duration)>[];

      final result = await policy.execute<String>(
        () async {
          attempts++;
          if (attempts < 3) {
            throw _TransientError('glitch #$attempts');
          }
          return 'ok';
        },
        onRetry: (int attempt, Object error, Duration nextDelay) {
          retryEvents.add((attempt, error, nextDelay));
        },
      );

      expect(result, equals('ok'));
      expect(attempts, equals(3));
      expect(retryEvents, hasLength(2));
      expect(retryEvents[0].$1, equals(1));
      expect(retryEvents[0].$2, isA<_TransientError>());
      expect(retryEvents[0].$3, equals(const Duration(milliseconds: 5)));
      expect(retryEvents[1].$1, equals(2));
      expect(retryEvents[1].$3, equals(const Duration(milliseconds: 10)));
    });

    test('stops immediately without retrying when retryIf returns false',
        () async {
      final policy = RetryPolicy(
        maxAttempts: 5,
        initialDelay: const Duration(milliseconds: 5),
        retryIf: (Object error) => error is _TransientError,
      );

      var attempts = 0;
      var retryCallbackCount = 0;

      await expectLater(
        policy.execute<void>(
          () async {
            attempts++;
            throw const _FatalError('bad input');
          },
          onRetry: (_, __, ___) => retryCallbackCount++,
        ),
        throwsA(isA<_FatalError>()),
      );

      expect(attempts, equals(1));
      expect(retryCallbackCount, equals(0));
    });

    test('throws RetryExhaustedException with last error and attempts count',
        () async {
      final policy = RetryPolicy(
        maxAttempts: 3,
        initialDelay: Duration.zero,
      );

      var attempts = 0;
      late RetryExhaustedException captured;

      try {
        await policy.execute<void>(() async {
          attempts++;
          throw _TransientError('failure #$attempts');
        });
        fail('Expected RetryExhaustedException');
      } on RetryExhaustedException catch (error) {
        captured = error;
      }

      expect(attempts, equals(3));
      expect(captured.statusCode, equals(503));
      expect(captured.code, equals('RETRY_EXHAUSTED'));
      expect(captured.attempts, equals(3));
      expect(captured.lastError, isA<_TransientError>());
      expect(
        (captured.lastError as _TransientError).message,
        equals('failure #3'),
      );
      expect(captured.cause, same(captured.lastError));
      expect(captured.toJson()['statusCode'], equals(503));
      expect(captured.toJson()['details'],
          equals(<String, dynamic>{'attempts': 3}));
    });

    test('uses custom errorMapper when retries are exhausted', () async {
      final policy = RetryPolicy(
        maxAttempts: 2,
        initialDelay: Duration.zero,
        errorMapper: (Object lastError, int attempts) => ZestException(
          statusCode: 502,
          code: 'UPSTREAM_BAD_GATEWAY',
          message: 'Upstream failed after $attempts tries',
          cause: lastError,
        ),
      );

      await expectLater(
        policy.execute<void>(() async => throw const _TransientError('down')),
        throwsA(
          isA<ZestException>()
              .having((ZestException e) => e.statusCode, 'statusCode', 502)
              .having(
                (ZestException e) => e.code,
                'code',
                'UPSTREAM_BAD_GATEWAY',
              ),
        ),
      );
    });
  });
}
