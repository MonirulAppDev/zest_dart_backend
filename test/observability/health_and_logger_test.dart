import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('Health probes, readiness, and ZestMetrics over HTTP', () {
    test(
        '/health returns 200 and /ready checks DB, cache, custom probes, and timeouts',
        () async {
      final db = InMemorySqlDriver();
      final cache = MemoryCache();
      addTearDown(cache.dispose);

      var customHealthy = true;
      var shouldTimeout = false;

      final registry = ZestHealthRegistry();
      registry.registerProbe(
        'worker',
        () async {
          if (shouldTimeout) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
          return customHealthy
              ? const HealthProbeResult.healthy(details: 'idle')
              : const HealthProbeResult.unhealthy(error: 'queue stalled');
        },
        timeout: const Duration(milliseconds: 30),
      );
      // Non-required probe failure should NOT mark overall readiness degraded.
      registry.registerProbe(
        'telemetry',
        () => const HealthProbeResult.unhealthy(error: 'optional offline'),
        required: false,
      );

      final app = Zest(handleSignals: false)
        ..useDatabase(db)
        ..useCache(cache)
        ..enableHealthEndpoints(registry: registry);

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      Future<(int, Map<String, dynamic>)> getJson(String path) async {
        final req = await client.get('127.0.0.1', app.port!, path);
        final res = await req.close();
        final body =
            jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
        return (res.statusCode, body);
      }

      final (healthCode, healthBody) = await getJson('/health');
      expect(healthCode, equals(200));
      expect(healthBody['status'], equals('ok'));
      expect(healthBody['uptimeSeconds'], isA<int>());

      // All required checks healthy (even with optional telemetry down) -> 200 OK.
      final (readyCode, readyBody) = await getJson('/ready');
      expect(readyCode, equals(200));
      expect(readyBody['status'], equals('ok'));
      final checks = readyBody['checks'] as Map<String, dynamic>;
      expect(
          (checks['database'] as Map<String, dynamic>)['status'], equals('ok'));
      expect((checks['cache'] as Map<String, dynamic>)['status'], equals('ok'));
      expect(
          (checks['worker'] as Map<String, dynamic>)['status'], equals('ok'));
      expect(
        (checks['telemetry'] as Map<String, dynamic>)['status'],
        equals('down'),
      );

      // Required probe returns unhealthy -> 503 degraded.
      customHealthy = false;
      final (failCode, failBody) = await getJson('/ready');
      expect(failCode, equals(503));
      expect(failBody['status'], equals('degraded'));

      // Timeout enforcement -> 503 degraded with timeout error.
      customHealthy = true;
      shouldTimeout = true;
      final (timeoutCode, timeoutBody) = await getJson('/ready');
      expect(timeoutCode, equals(503));
      final timeoutChecks = timeoutBody['checks'] as Map<String, dynamic>;
      expect(
        (timeoutChecks['worker'] as Map<String, dynamic>)['error'],
        contains('Timed out'),
      );

      // Closing DB also degrades readiness -> 503.
      shouldTimeout = false;
      await db.close();
      final (dbDownCode, dbDownBody) = await getJson('/ready');
      expect(dbDownCode, equals(503));
      final dbDownChecks = dbDownBody['checks'] as Map<String, dynamic>;
      expect(
        (dbDownChecks['database'] as Map<String, dynamic>)['status'],
        equals('down'),
      );
    });

    test(
        'ZestMetrics tracks counts, errorCount, statusCounts, and exposes /metrics',
        () async {
      final metrics = ZestMetrics();
      final app = Zest(handleSignals: false)
        ..use(recoverMiddleware())
        ..enableMetricsEndpoint(metrics: metrics)
        ..get('/ok', (ZestRequest req) => ZestResponse.text('ok'))
        ..get('/boom', (ZestRequest req) => throw StateError('boom'));

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      Future<int> hit(String path) async {
        final req = await client.get('127.0.0.1', app.port!, path);
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      }

      expect(await hit('/ok'), equals(200));
      expect(await hit('/ok'), equals(200));
      expect(await hit('/missing'), equals(404));
      expect(await hit('/boom'), equals(500));

      final metricsReq = await client.get('127.0.0.1', app.port!, '/metrics');
      final metricsRes = await metricsReq.close();
      expect(metricsRes.statusCode, equals(200));
      final payload = jsonDecode(await utf8.decodeStream(metricsRes))
          as Map<String, dynamic>;

      // 4 preceding requests completed before /metrics responded.
      expect(payload['totalRequests'], equals(4));
      expect(payload['errorCount'], equals(1));
      final counts = payload['statusCounts'] as Map<String, dynamic>;
      expect(counts['200'], equals(2));
      expect(counts['404'], equals(1));
      expect(counts['500'], equals(1));
      expect(payload['avgLatencyMs'], isA<num>());
    });
  });

  group('JsonLogger and jsonLoggingMiddleware', () {
    test(
        'emits structured single-line JSON logs with correlation IDs and redacts sensitive headers',
        () async {
      final logBuffer = StringBuffer();
      final logger = JsonLogger(
        sink: logBuffer,
        minimumLevel: LogLevel.info,
        serviceName: 'orders-service',
        clock: () => DateTime.utc(2026, 11, 30, 10, 0, 0),
      );

      // Debug logs below minimumLevel are skipped.
      logger.debug('hidden trace');
      expect(logBuffer.isEmpty, isTrue);

      final app = Zest(handleSignals: false)
        ..use(recoverMiddleware())
        ..use(
          jsonLoggingMiddleware(
            logger: logger,
            logHeaders: true,
            extraRedactedHeaders: const <String>{'x-secret-token'},
          ),
        )
        ..get(
            '/items',
            (ZestRequest req) =>
                ZestResponse.json(<String, dynamic>{'ok': true}))
        ..get(
            '/fail',
            (ZestRequest req) =>
                throw BadRequestException(message: 'Bad param'));

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      final req1 = await client.get('127.0.0.1', app.port!, '/items');
      req1.headers.set('X-Request-Id', 'corr-123');
      req1.headers.set('Authorization', 'Bearer super-secret-jwt');
      req1.headers.set('Cookie', 'session=secret');
      req1.headers.set('X-Api-Key', 'key-xyz');
      req1.headers.set('X-Secret-Token', 'top-secret');
      req1.headers.set('X-Custom-Client', 'flutter-app');
      final res1 = await req1.close();
      await res1.drain<void>();

      final req2 = await client.get('127.0.0.1', app.port!, '/fail');
      req2.headers.set('X-Request-Id', 'corr-456');
      final res2 = await req2.close();
      await res2.drain<void>();

      final lines = LineSplitter.split(logBuffer.toString().trim()).toList();
      expect(lines, hasLength(2));

      final log1 = jsonDecode(lines[0]) as Map<String, dynamic>;
      expect(log1['timestamp'], equals('2026-11-30T10:00:00.000Z'));
      expect(log1['level'], equals('info'));
      expect(log1['service'], equals('orders-service'));
      expect(log1['requestId'], equals('corr-123'));
      expect(log1['method'], equals('GET'));
      expect(log1['path'], equals('/items'));
      expect(log1['statusCode'], equals(200));
      expect(log1['durationMs'], isA<int>());

      final loggedHeaders = log1['headers'] as Map<String, dynamic>;
      expect(loggedHeaders['authorization'], equals('[REDACTED]'));
      expect(loggedHeaders['cookie'], equals('[REDACTED]'));
      expect(loggedHeaders['x-api-key'], equals('[REDACTED]'));
      expect(loggedHeaders['x-secret-token'], equals('[REDACTED]'));
      expect(loggedHeaders['x-custom-client'], equals('flutter-app'));

      final log2 = jsonDecode(lines[1]) as Map<String, dynamic>;
      expect(log2['level'], equals('warn'));
      expect(log2['requestId'], equals('corr-456'));
      expect(log2['statusCode'], equals(400));
      expect(log2['error'], contains('Bad param'));
    });
  });
}
