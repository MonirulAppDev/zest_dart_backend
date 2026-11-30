import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _FakeCustomCache implements CacheAdapter {
  final Map<String, Object?> store = <String, Object?>{};
  int getCalls = 0;
  int setCalls = 0;

  @override
  Future<void> clear() async => store.clear();

  @override
  Future<void> delete(String key) async => store.remove(key);

  @override
  Future<bool> exists(String key) async => store.containsKey(key);

  @override
  Future<T?> get<T>(String key) async {
    getCalls++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final val = store[key];
    return val is T ? val : null;
  }

  @override
  Future<void> set<T>(String key, T value, {Duration? ttl}) async {
    setCalls++;
    store[key] = value;
  }
}

void main() {
  group('MemoryCache basic operations and TTL', () {
    test(
        'supports set, get, exists, delete, clear, and explicit nullable cache',
        () async {
      final cache = MemoryCache();
      addTearDown(cache.dispose);

      expect(await cache.exists('missing'), isFalse);
      expect(await cache.get<String>('missing'), isNull);

      await cache.set<String>('greeting', 'hello');
      expect(await cache.exists('greeting'), isTrue);
      expect(await cache.get<String>('greeting'), equals('hello'));
      expect(cache.hits, equals(1));
      expect(cache.misses, equals(1));

      // Type mismatch throws StateError for early bug detection.
      await expectLater(cache.get<int>('greeting'), throwsStateError);

      // Explicit null value stored with nullable type parameter.
      await cache.set<String?>('nullable', null);
      expect(await cache.exists('nullable'), isTrue);
      expect(await cache.get<String?>('nullable'), isNull);

      var nullableLoaderRuns = 0;
      final loadedNull = await cache.getOrSet<String?>('nullable', () async {
        nullableLoaderRuns++;
        return 'should-not-run';
      });
      expect(loadedNull, isNull);
      expect(nullableLoaderRuns, equals(0));

      await cache.delete('greeting');
      expect(await cache.exists('greeting'), isFalse);

      await cache.clear();
      expect(cache.length, equals(0));
    });

    test('expires entries lazily based on TTL and supports clock injection',
        () async {
      var now = DateTime.utc(2026, 1, 1, 12, 0, 0);
      final cache = MemoryCache(
        defaultTtl: const Duration(seconds: 10),
        clock: () => now,
      );
      addTearDown(cache.dispose);

      await cache.set<String>('defaulted', 'v1');
      await cache.set<String>(
        'short',
        'v2',
        ttl: const Duration(seconds: 3),
      );

      final entry = cache.entryFor<String>('short');
      expect(entry, isNotNull);
      expect(entry!.remainingTtl(now), equals(const Duration(seconds: 3)));
      expect(entry.isExpiredAt(now), isFalse);

      // Advance 3 seconds -> 'short' expires, 'defaulted' still valid (7s left).
      now = now.add(const Duration(seconds: 3));
      expect(await cache.exists('short'), isFalse);
      expect(await cache.get<String>('short'), isNull);
      expect(await cache.get<String>('defaulted'), equals('v1'));
      expect(
        cache.entryFor<String>('defaulted')!.remainingTtl(now),
        equals(const Duration(seconds: 7)),
      );

      // Zero TTL expires immediately and negative TTL throws ArgumentError.
      await cache.set<String>('zero', 'v3', ttl: Duration.zero);
      expect(await cache.exists('zero'), isFalse);
      await expectLater(
        cache.set<String>('bad', 'x', ttl: const Duration(seconds: -1)),
        throwsArgumentError,
      );
    });

    test(
        'expires entries with real wall-clock delay and periodic timer cleanup',
        () async {
      final cache = MemoryCache(
        cleanupInterval: const Duration(milliseconds: 20),
      );
      addTearDown(cache.dispose);

      await cache.set<int>(
        'ephemeral',
        42,
        ttl: const Duration(milliseconds: 25),
      );
      expect(cache.length, equals(1));

      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(cache.length, equals(0));
      expect(await cache.get<int>('ephemeral'), isNull);

      cache.dispose();
      cache.dispose(); // Idempotent.
      expect(cache.isDisposed, isTrue);
      await expectLater(cache.get<int>('ephemeral'), throwsStateError);
    });

    test(
        'integrates periodic cleanup with CronScheduler and cleans up on dispose',
        () async {
      var now = DateTime.utc(2026, 6, 1, 10, 0, 0);
      final scheduler = CronScheduler(clock: () => now);
      addTearDown(scheduler.dispose);

      final cache = MemoryCache(
        scheduler: scheduler,
        cleanupInterval: const Duration(milliseconds: 20),
        clock: () => now,
      );
      addTearDown(cache.dispose);

      expect(scheduler.jobs, hasLength(1));
      await cache.set<String>('k1', 'v1', ttl: const Duration(seconds: 5));
      expect(cache.length, equals(1));

      now = now.add(const Duration(seconds: 6));
      await scheduler.runNow(scheduler.jobs.first.name);
      expect(cache.length, equals(0));

      cache.dispose();
      expect(scheduler.jobs, isEmpty);
    });
  });

  group('MemoryCache eviction policies', () {
    test('evicts least-recently-used entries under LRU policy', () async {
      final cache = MemoryCache(
        maxEntries: 2,
        evictionPolicy: CacheEvictionPolicy.lru,
      );
      addTearDown(cache.dispose);

      await cache.set<int>('a', 1);
      await cache.set<int>('b', 2);

      // Access 'a' so 'b' becomes least-recently-used.
      expect(await cache.get<int>('a'), equals(1));

      await cache.set<int>('c', 3);
      expect(cache.evictions, equals(1));
      expect(await cache.exists('a'), isTrue);
      expect(await cache.exists('b'), isFalse);
      expect(await cache.exists('c'), isTrue);
    });

    test(
        'evicts oldest inserted entry under FIFO policy and purges expired first',
        () async {
      var now = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final cache = MemoryCache(
        maxEntries: 2,
        evictionPolicy: CacheEvictionPolicy.fifo,
        clock: () => now,
      );
      addTearDown(cache.dispose);

      await cache.set<int>('a', 1, ttl: const Duration(seconds: 5));
      await cache.set<int>('b', 2);

      // Reading 'a' does not change FIFO order, and advancing past TTL purges
      // 'a' without counting as capacity eviction when inserting 'c'.
      expect(await cache.get<int>('a'), equals(1));
      now = now.add(const Duration(seconds: 6));
      await cache.set<int>('c', 3);

      expect(cache.evictions, equals(0));
      expect(await cache.exists('a'), isFalse);
      expect(await cache.exists('b'), isTrue);
      expect(await cache.exists('c'), isTrue);

      // Now both 'b' and 'c' are live; reading 'b' still evicts 'b' first in FIFO.
      expect(await cache.get<int>('b'), equals(2));
      await cache.set<int>('d', 4);
      expect(cache.evictions, equals(1));
      expect(await cache.exists('b'), isFalse);
      expect(await cache.exists('c'), isTrue);
      expect(await cache.exists('d'), isTrue);
    });
  });

  group('getOrSet cache stampede coalescing', () {
    test('coalesces concurrent misses in MemoryCache into one loader execution',
        () async {
      final cache = MemoryCache();
      addTearDown(cache.dispose);

      var loaderCalls = 0;
      final gate = Completer<String>();

      Future<String> fetchProfile() {
        loaderCalls++;
        return gate.future;
      }

      final futures = List<Future<String>>.generate(
        10,
        (_) => cache.getOrSet<String>(
          'profile:42',
          fetchProfile,
          ttl: const Duration(seconds: 30),
        ),
      );

      expect(loaderCalls, equals(1));

      gate.complete('alice');
      final results = await Future.wait<String>(futures);
      expect(results, everyElement(equals('alice')));
      expect(loaderCalls, equals(1));

      // Subsequent call hits cache without running loader.
      final cached = await cache.getOrSet<String>('profile:42', fetchProfile);
      expect(cached, equals('alice'));
      expect(loaderCalls, equals(1));
    });

    test('propagates loader errors cleanly without caching and allows retry',
        () async {
      final cache = MemoryCache();
      addTearDown(cache.dispose);

      var attempts = 0;
      final gate = Completer<int>();

      final f1 = cache.getOrSet<int>('calc', () {
        attempts++;
        return gate.future;
      });
      final f2 = cache.getOrSet<int>('calc', () async {
        attempts++;
        return 999;
      });

      expect(attempts, equals(1));
      gate.completeError(StateError('upstream failed'));

      await Future.wait<void>(<Future<void>>[
        expectLater(f1, throwsStateError),
        expectLater(f2, throwsStateError),
      ]);
      expect(await cache.exists('calc'), isFalse);

      // Next call invokes loader fresh and succeeds.
      final recovered = await cache.getOrSet<int>('calc', () async {
        attempts++;
        return 77;
      });
      expect(recovered, equals(77));
      expect(attempts, equals(2));
    });

    test('prevents stale in-flight load from resurrecting deleted entry',
        () async {
      final cache = MemoryCache();
      addTearDown(cache.dispose);

      final gate = Completer<String>();
      final loading = cache.getOrSet<String>('item', () => gate.future);

      await cache.delete('item');
      gate.complete('stale');
      expect(await loading, equals('stale'));

      expect(await cache.exists('item'), isFalse);
      expect(await cache.get<String>('item'), isNull);
    });

    test('supports stampede coalescing on custom CacheAdapter implementations',
        () async {
      final CacheAdapter adapter = _FakeCustomCache();
      var loaderCalls = 0;
      final gate = Completer<String>();

      Future<String> loader() {
        loaderCalls++;
        return gate.future;
      }

      final pending = Future.wait<String>(<Future<String>>[
        adapter.getOrSet<String>('k', loader),
        adapter.getOrSet<String>('k', loader),
        adapter.getOrSet<String>('k', loader),
      ]);

      gate.complete('remote-value');
      final values = await pending;
      expect(values,
          equals(<String>['remote-value', 'remote-value', 'remote-value']));
      expect(loaderCalls, equals(1));

      final hit = await adapter.getOrSet<String>('k', () async {
        loaderCalls++;
        return 'other';
      });
      expect(hit, equals('remote-value'));
      expect(loaderCalls, equals(1));
    });
  });

  group('ZestRequest and Zest cache integration', () {
    test('exposes req.cache and req.getOrSetCache across HTTP handlers',
        () async {
      final app = Zest(handleSignals: false);
      final cache = app.useMemoryCache(maxEntries: 50);

      var expensiveCalls = 0;

      app.get('/items/:id', (ZestRequest req) async {
        expect(req.cache, isNotNull);
        final id = req.param('id');
        final value = await req.getOrSetCache<String>(
          'item:$id',
          () async {
            expensiveCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return 'payload-$id';
          },
          ttl: const Duration(seconds: 30),
        );
        return ZestResponse.json(<String, dynamic>{
          'id': id,
          'value': value,
          'loads': expensiveCalls,
        });
      });

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      Future<Map<String, dynamic>> fetchItem(String id) async {
        final request = await client.get('127.0.0.1', app.port!, '/items/$id');
        final response = await request.close();
        final body = await utf8.decodeStream(response);
        expect(response.statusCode, equals(200));
        return jsonDecode(body) as Map<String, dynamic>;
      }

      // Send 5 concurrent requests for the same uncached item -> 1 load only.
      final results = await Future.wait<Map<String, dynamic>>(
        List<Future<Map<String, dynamic>>>.generate(5, (_) => fetchItem('abc')),
      );
      expect(expensiveCalls, equals(1));
      for (final json in results) {
        expect(json['value'], equals('payload-abc'));
      }

      await app.shutdown();
      expect(cache.isDisposed, isTrue);
    });

    test(
        'throws StateError on req.getOrSetCache when no CacheAdapter registered',
        () async {
      final app = Zest(handleSignals: false);
      app.use(recoverMiddleware());
      app.get('/no-cache', (ZestRequest req) async {
        expect(req.cache, isNull);
        await req.getOrSetCache<String>('k', () async => 'v');
        return ZestResponse.text('ok');
      });

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      final request = await client.get('127.0.0.1', app.port!, '/no-cache');
      final response = await request.close();
      expect(response.statusCode, equals(500));
      await response.drain<void>();
    });
  });
}
