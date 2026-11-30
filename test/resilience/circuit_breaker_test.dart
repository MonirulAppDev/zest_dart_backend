import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('CircuitBreaker state transitions and execution', () {
    test(
        'trips to open after failureThreshold, fails fast, transitions to halfOpen, and closes after recovery',
        () async {
      var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final transitions = <(CircuitState, CircuitState)>[];

      final breaker = CircuitBreaker(
        name: 'billing-api',
        failureThreshold: 3,
        successThresholdInHalfOpen: 2,
        openDuration: const Duration(seconds: 10),
        clock: () => now,
        onStateChange: (CircuitState from, CircuitState to) {
          transitions.add((from, to));
        },
      );

      expect(breaker.state, equals(CircuitState.closed));
      expect(breaker.failureCount, equals(0));
      expect(breaker.openedAt, isNull);

      // 2 failures -> still closed, then 1 success resets consecutive failures.
      for (var i = 0; i < 2; i++) {
        await expectLater(
          breaker.execute<String>(() async => throw StateError('fail $i')),
          throwsStateError,
        );
      }
      expect(breaker.failureCount, equals(2));
      expect(breaker.state, equals(CircuitState.closed));

      expect(await breaker.execute<String>(() async => 'ok'), equals('ok'));
      expect(breaker.failureCount, equals(0));

      // 3 consecutive failures -> opens circuit.
      for (var i = 0; i < 3; i++) {
        await expectLater(
          breaker.execute<String>(() async => throw StateError('boom $i')),
          throwsStateError,
        );
      }
      expect(breaker.state, equals(CircuitState.open));
      expect(breaker.failureCount, equals(3));
      expect(breaker.openedAt, equals(now));

      // While open before openDuration elapses -> action skipped & CircuitOpenException thrown.
      now = now.add(const Duration(seconds: 4));
      var actionCalled = false;
      await expectLater(
        breaker.execute<String>(() async {
          actionCalled = true;
          return 'should-not-run';
        }),
        throwsA(
          isA<CircuitOpenException>()
              .having(
                  (CircuitOpenException e) => e.statusCode, 'statusCode', 503)
              .having(
                (CircuitOpenException e) => e.circuitName,
                'circuitName',
                'billing-api',
              )
              .having(
                (CircuitOpenException e) => e.retryAfter,
                'retryAfter',
                const Duration(seconds: 6),
              ),
        ),
      );
      expect(actionCalled, isFalse);

      // Fallback runs cleanly while open without invoking action.
      final fallbackResult = await breaker.execute<String>(
        () async {
          actionCalled = true;
          return 'live';
        },
        fallback: (Object error) {
          expect(error, isA<CircuitOpenException>());
          return 'cached-fallback';
        },
      );
      expect(actionCalled, isFalse);
      expect(fallbackResult, equals('cached-fallback'));

      // Advance past cooldown -> transitions open -> halfOpen.
      now = now.add(const Duration(seconds: 6));
      expect(breaker.state, equals(CircuitState.halfOpen));

      // First probe succeeds -> still halfOpen (successThresholdInHalfOpen = 2).
      expect(
        await breaker.execute<String>(() async => 'probe-1'),
        equals('probe-1'),
      );
      expect(breaker.state, equals(CircuitState.halfOpen));
      expect(breaker.halfOpenSuccessCount, equals(1));

      // Second probe fails -> reopens immediately.
      await expectLater(
        breaker.execute<String>(() async => throw StateError('flaky')),
        throwsStateError,
      );
      expect(breaker.state, equals(CircuitState.open));
      expect(breaker.openedAt, equals(now));

      // Wait cooldown again and succeed 2 consecutive probes -> closes circuit.
      now = now.add(const Duration(seconds: 10));
      expect(breaker.state, equals(CircuitState.halfOpen));
      expect(
        await breaker.execute<String>(() async => 'probe-a'),
        equals('probe-a'),
      );
      expect(breaker.state, equals(CircuitState.halfOpen));
      expect(
        await breaker.execute<String>(() async => 'probe-b'),
        equals('probe-b'),
      );
      expect(breaker.state, equals(CircuitState.closed));
      expect(breaker.failureCount, equals(0));
      expect(breaker.openedAt, isNull);

      expect(
        transitions,
        equals(<(CircuitState, CircuitState)>[
          (CircuitState.closed, CircuitState.open),
          (CircuitState.open, CircuitState.halfOpen),
          (CircuitState.halfOpen, CircuitState.open),
          (CircuitState.open, CircuitState.halfOpen),
          (CircuitState.halfOpen, CircuitState.closed),
        ]),
      );
    });

    test('supports real-time openDuration cooldown and manual reset()',
        () async {
      final breaker = CircuitBreaker(
        failureThreshold: 1,
        successThresholdInHalfOpen: 1,
        openDuration: const Duration(milliseconds: 30),
      );

      await expectLater(
        breaker.execute<void>(() async => throw Exception('down')),
        throwsException,
      );
      expect(breaker.state, equals(CircuitState.open));

      // Manual reset returns to closed immediately.
      breaker.reset();
      expect(breaker.state, equals(CircuitState.closed));
      expect(breaker.failureCount, equals(0));

      // Trip again and wait real wall-clock openDuration.
      await expectLater(
        breaker.execute<void>(() async => throw Exception('down again')),
        throwsException,
      );
      expect(breaker.state, equals(CircuitState.open));

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(breaker.state, equals(CircuitState.halfOpen));
      expect(await breaker.execute<String>(() async => 'healthy'), 'healthy');
      expect(breaker.state, equals(CircuitState.closed));
    });

    test(
        'respects recordFailureIf predicate and runs fallback on action failures',
        () async {
      final breaker = CircuitBreaker(
        failureThreshold: 2,
        recordFailureIf: (Object error) => error is TimeoutException,
      );

      // Non-recorded errors (FormatException) do not trip breaker.
      for (var i = 0; i < 4; i++) {
        await expectLater(
          breaker
              .execute<String>(() async => throw const FormatException('400')),
          throwsFormatException,
        );
      }
      expect(breaker.state, equals(CircuitState.closed));
      expect(breaker.failureCount, equals(0));

      // Recorded errors with fallback still trip breaker cleanly.
      final r1 = await breaker.execute<String>(
        () async => throw TimeoutException('slow #1'),
        fallback: (_) => 'degraded-1',
      );
      final r2 = await breaker.execute<String>(
        () async => throw TimeoutException('slow #2'),
        fallback: (_) => 'degraded-2',
      );
      expect(r1, equals('degraded-1'));
      expect(r2, equals('degraded-2'));
      expect(breaker.state, equals(CircuitState.open));
    });

    test(
        'supports sliding failureWindow mode and bounds halfOpen concurrent probes',
        () async {
      var now = DateTime.utc(2026, 6, 1, 0, 0, 0);
      final breaker = CircuitBreaker(
        failureThreshold: 3,
        successThresholdInHalfOpen: 1,
        openDuration: const Duration(seconds: 5),
        failureWindow: const Duration(seconds: 10),
        clock: () => now,
      );

      // 2 failures at t=0, then an intervening success does NOT erase window.
      await expectLater(
        breaker.execute<void>(() async => throw StateError('e1')),
        throwsStateError,
      );
      await expectLater(
        breaker.execute<void>(() async => throw StateError('e2')),
        throwsStateError,
      );
      expect(await breaker.execute<int>(() async => 1), equals(1));
      expect(breaker.failureCount, equals(2));

      // Advance 11s so old failures slide out of the 10s window.
      now = now.add(const Duration(seconds: 11));
      expect(breaker.failureCount, equals(0));

      // 3 failures within 10s trip the breaker.
      for (var i = 0; i < 3; i++) {
        await expectLater(
          breaker.execute<void>(() async => throw StateError('win-$i')),
          throwsStateError,
        );
      }
      expect(breaker.state, equals(CircuitState.open));

      // Wait cooldown -> enter halfOpen with max 1 concurrent probe.
      now = now.add(const Duration(seconds: 5));
      final probeGate = Completer<String>();
      final firstProbe = breaker.execute<String>(() => probeGate.future);

      // Second concurrent call in halfOpen is rejected immediately.
      await expectLater(
        breaker.execute<String>(() async => 'excess'),
        throwsA(isA<CircuitOpenException>()),
      );

      probeGate.complete('probe-ok');
      expect(await firstProbe, equals('probe-ok'));
      expect(breaker.state, equals(CircuitState.closed));
    });

    test('serializes CircuitOpenException as HTTP 503 in Zest pipeline',
        () async {
      final app = Zest(handleSignals: false);
      app.use(recoverMiddleware());

      final breaker = CircuitBreaker(failureThreshold: 1);
      final retry = RetryPolicy(maxAttempts: 2, initialDelay: Duration.zero);

      app.get('/downstream', (ZestRequest req) async {
        final data = await breaker.execute<String>(() {
          return retry.execute<String>(
            () async => throw TimeoutException('downstream timeout'),
          );
        });
        return ZestResponse.text(data);
      });

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      // 1st request exhausts retries -> throws RetryExhaustedException (503) and trips breaker.
      final req1 = await client.get('127.0.0.1', app.port!, '/downstream');
      final res1 = await req1.close();
      final body1 =
          jsonDecode(await utf8.decodeStream(res1)) as Map<String, dynamic>;
      expect(res1.statusCode, equals(503));
      expect(body1['code'], equals('RETRY_EXHAUSTED'));
      expect(breaker.state, equals(CircuitState.open));

      // 2nd request hits open circuit immediately -> throws CircuitOpenException (503).
      final req2 = await client.get('127.0.0.1', app.port!, '/downstream');
      final res2 = await req2.close();
      final body2 =
          jsonDecode(await utf8.decodeStream(res2)) as Map<String, dynamic>;
      expect(res2.statusCode, equals(503));
      expect(body2['code'], equals('CIRCUIT_OPEN'));
    });
  });
}
