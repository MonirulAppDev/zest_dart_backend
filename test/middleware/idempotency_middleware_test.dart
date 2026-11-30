import 'dart:async';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('idempotencyMiddleware', () {
    test(
        'replays identical POST responses with X-Idempotency-Replayed header and detects payload mismatch with 409',
        () async {
      var executionCount = 0;
      final cache = MemoryCache();
      addTearDown(cache.dispose);
      final store = CacheIdempotencyStore(cache);

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.use(idempotencyMiddleware(store: store));

      app.post('/payments', (ZestRequest req) async {
        final body = await req.readJsonObject();
        executionCount++;
        return ZestResponse.json(
          <String, dynamic>{
            'chargeId': 'chg_$executionCount',
            'amount': body['amount'],
          },
          statusCode: 201,
        ).setHeader('X-Charge-Run', '$executionCount');
      });

      app.get('/payments', (ZestRequest req) {
        executionCount++;
        return ZestResponse.json(<String, dynamic>{'calls': executionCount});
      });

      // 1. GET bypasses idempotency middleware.
      final getRes = await app.request(
        path: '/payments',
        headers: const <String, String>{'idempotency-key': 'ignored-get'},
      );
      getRes.expectStatus(200);
      expect(getRes.header('x-idempotency-replayed'), isNull);
      expect(executionCount, 1);

      // 2. First POST executes handler once and returns fresh response without replay header.
      final firstPost = await app.request(
        method: 'POST',
        path: '/payments',
        headers: const <String, String>{'Idempotency-Key': 'pay-key-1'},
        body: const <String, dynamic>{'amount': 2500},
      );
      firstPost.expectStatus(201);
      expect(firstPost.header('x-idempotency-replayed'), isNull);
      expect(firstPost.header('x-charge-run'), '2');
      expect(firstPost.jsonMap(), <String, dynamic>{
        'chargeId': 'chg_2',
        'amount': 2500,
      });
      expect(executionCount, 2);

      // 3. Replaying same key + same payload skips handler and returns cached response + header.
      final replayedPost = await app.request(
        method: 'POST',
        path: '/payments',
        headers: const <String, String>{'Idempotency-Key': 'pay-key-1'},
        body: const <String, dynamic>{'amount': 2500},
      );
      replayedPost.expectStatus(201);
      expect(replayedPost.header('x-idempotency-replayed'), 'true');
      expect(replayedPost.header('x-charge-run'), '2');
      expect(replayedPost.jsonMap(), <String, dynamic>{
        'chargeId': 'chg_2',
        'amount': 2500,
      });
      expect(executionCount, 2);

      // 4. Same Idempotency-Key with a modified payload triggers 409 ConflictException.
      final mismatchPost = await app.request(
        method: 'POST',
        path: '/payments',
        headers: const <String, String>{'Idempotency-Key': 'pay-key-1'},
        body: const <String, dynamic>{'amount': 9999},
      );
      mismatchPost.expectStatus(409);
      expect(mismatchPost.jsonMap()['code'], 'IDEMPOTENCY_PAYLOAD_MISMATCH');
      expect(executionCount, 2);
    });

    test(
        'handles concurrent in-flight duplicates and releases locks on errors or missing required keys',
        () async {
      final gate = Completer<void>();
      var calls = 0;

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.use(idempotencyMiddleware(required: true));

      app.post('/orders', (ZestRequest req) async {
        final body = await req.readJsonObject();
        calls++;
        if (body['fail'] == true) {
          throw InternalServerException(message: 'temporary failure');
        }
        if (body['wait'] == true) {
          await gate.future;
        }
        return ZestResponse.json(
          <String, dynamic>{'orderNo': calls},
          statusCode: 201,
        );
      });

      // Missing Idempotency-Key when required: true -> 400.
      final missingRes = await app.request(
        method: 'POST',
        path: '/orders',
        body: const <String, dynamic>{'item': 'book'},
      );
      missingRes.expectStatus(400);
      expect(missingRes.jsonMap()['code'], 'MISSING_IDEMPOTENCY_KEY');

      // Failed execution releases the reservation so retry succeeds.
      final failedRes = await app.request(
        method: 'POST',
        path: '/orders',
        headers: const <String, String>{'Idempotency-Key': 'retry-after-fail'},
        body: const <String, dynamic>{'fail': true},
      );
      failedRes.expectStatus(500);
      expect(calls, 1);

      final retriedOk = await app.request(
        method: 'POST',
        path: '/orders',
        headers: const <String, String>{'Idempotency-Key': 'retry-after-fail'},
        body: const <String, dynamic>{'fail': false},
      );
      retriedOk.expectStatus(201);
      expect(retriedOk.jsonMap()['orderNo'], 2);
      expect(calls, 2);

      // Concurrent duplicate while request #1 is suspended returns 409 IDEMPOTENCY_IN_FLIGHT.
      final firstFuture = app.request(
        method: 'POST',
        path: '/orders',
        headers: const <String, String>{'Idempotency-Key': 'concurrent-1'},
        body: const <String, dynamic>{'wait': true},
      );
      // Let firstFuture acquire reservation and reach gate.future.
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final concurrentDuplicate = await app.request(
        method: 'POST',
        path: '/orders',
        headers: const <String, String>{'Idempotency-Key': 'concurrent-1'},
        body: const <String, dynamic>{'wait': true},
      );
      concurrentDuplicate.expectStatus(409);
      expect(concurrentDuplicate.jsonMap()['code'], 'IDEMPOTENCY_IN_FLIGHT');

      gate.complete();
      final firstCompleted = await firstFuture;
      firstCompleted.expectStatus(201);
      expect(calls, 3);
    });
  });
}
