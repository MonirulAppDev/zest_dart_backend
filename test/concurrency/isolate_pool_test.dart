import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

int _square(int value) => value * value;

Future<String> _delayedEcho(Map<String, Object> args) async {
  final id = args['id'] as int;
  final delayMs = args['delayMs'] as int;
  await Future<void>.delayed(Duration(milliseconds: delayMs));
  return 'done:$id';
}

int _failingTask(int input) {
  throw ArgumentError('Invalid input $input');
}

int _infiniteCpuSpin(int _) {
  while (true) {}
}

void main() {
  group('IsolatePool execution, queueing, and stats', () {
    test('executes tasks in parallel across workers and tracks stats',
        () async {
      final pool = IsolatePool(workerCount: 2);
      addTearDown(pool.dispose);

      await pool.ensureInitialized();
      expect(pool.isInitialized, isTrue);

      final stopwatch = Stopwatch()..start();
      final results = await Future.wait<String>(<Future<String>>[
        pool.run(_delayedEcho, <String, Object>{'id': 1, 'delayMs': 80}),
        pool.run(_delayedEcho, <String, Object>{'id': 2, 'delayMs': 80}),
      ]);
      stopwatch.stop();

      expect(results, equals(<String>['done:1', 'done:2']));
      // Two 80ms tasks across 2 workers should finish well under 160ms+overhead.
      expect(stopwatch.elapsedMilliseconds, lessThan(220));
      expect(pool.completedTasks, equals(2));
      expect(pool.failedTasks, equals(0));
      expect(pool.activeWorkers, equals(0));
      expect(pool.queuedTasks, equals(0));
    });

    test('processes excess tasks via FIFO queue and enforces maxQueueSize',
        () async {
      final pool = IsolatePool(workerCount: 1, maxQueueSize: 2);
      addTearDown(pool.dispose);

      await pool.ensureInitialized();

      final order = <String>[];
      final f1 = pool
          .run(_delayedEcho, <String, Object>{'id': 1, 'delayMs': 40}).then(
              (String v) {
        order.add(v);
        return v;
      });
      final f2 = pool
          .run(_delayedEcho, <String, Object>{'id': 2, 'delayMs': 10}).then(
              (String v) {
        order.add(v);
        return v;
      });
      final f3 = pool
          .run(_delayedEcho, <String, Object>{'id': 3, 'delayMs': 10}).then(
              (String v) {
        order.add(v);
        return v;
      });

      expect(pool.activeWorkers, equals(1));
      expect(pool.queuedTasks, equals(2));

      // 4th task exceeds maxQueueSize=2 while worker is busy.
      await expectLater(
        pool.run(_square, 5),
        throwsA(isA<IsolatePoolQueueFullException>()),
      );

      final values = await Future.wait<String>(<Future<String>>[f1, f2, f3]);
      expect(values, equals(<String>['done:1', 'done:2', 'done:3']));
      expect(order, equals(<String>['done:1', 'done:2', 'done:3']));
    });

    test('recovers cleanly from task exceptions and infinite-loop timeouts',
        () async {
      final pool = IsolatePool(workerCount: 1);
      addTearDown(pool.dispose);

      // Normal failure does not poison worker.
      await expectLater(
        pool.execute(_failingTask, 99),
        throwsA(isA<ArgumentError>()),
      );
      expect(pool.failedTasks, equals(1));
      expect(await pool.run(_square, 7), equals(49));

      // Infinite CPU spin times out, kills & replaces worker cleanly.
      await expectLater(
        pool.run(
          _infiniteCpuSpin,
          0,
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<IsolateTaskTimeoutException>()),
      );
      expect(pool.failedTasks, equals(2));

      // Replacement worker handles subsequent work cleanly.
      expect(await pool.run(_square, 9), equals(81));
      expect(pool.completedTasks, equals(2));
    });

    test('cancels queued tasks on dispose() and rejects new submissions',
        () async {
      final pool = IsolatePool(workerCount: 1);
      await pool.ensureInitialized();

      final active = pool.run(
        _delayedEcho,
        <String, Object>{'id': 1, 'delayMs': 50},
      );
      final queued = pool.run(
        _delayedEcho,
        <String, Object>{'id': 2, 'delayMs': 10},
      );

      final queuedExpectation = expectLater(
        queued,
        throwsA(isA<IsolatePoolDisposedException>()),
      );

      await pool.dispose();
      expect(pool.isDisposed, isTrue);
      expect(await active, equals('done:1'));
      await queuedExpectation;

      await expectLater(
        pool.run(_square, 4),
        throwsA(isA<IsolatePoolDisposedException>()),
      );
    });
  });

  group('IsolatePool Zest & ZestRequest integration', () {
    test(
        'pre-warms on boot(), runs via req.runInIsolate(), and disposes on shutdown',
        () async {
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      );

      final pool = app.useIsolatePool(workerCount: 2);
      app.get('/square/:n', (ZestRequest req) async {
        final n = int.parse(req.param('n'));
        final squared = await req.runInIsolate(_square, n);
        return ZestResponse.json(<String, dynamic>{'result': squared});
      });

      await app.listen(host: '127.0.0.1', port: 0);
      expect(pool.isInitialized, isTrue);
      expect(await app.runHeavy(_square, 6), equals(36));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final request = await client.get('127.0.0.1', app.port!, '/square/12');
      final response = await request.close();
      final body =
          jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;

      expect(response.statusCode, equals(200));
      expect(body['result'], equals(144));

      await app.shutdown();
      expect(pool.isDisposed, isTrue);
    });
  });
}
