import 'dart:async';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('PrometheusRegistry and core metric types', () {
    test(
        'renders Counter, Gauge, Histogram with # HELP, # TYPE, cumulative buckets, and escaping',
        () {
      final registry = PrometheusRegistry();

      final jobs = registry.counter(
        name: 'app_jobs_total',
        help: 'Total jobs processed with "quotes"\nand slashes \\',
        labelNames: const <String>['queue', 'status'],
      );
      jobs.inc(labels: const <String, String>{'queue': 'mail', 'status': 'ok'});
      jobs.labels(const <String, String>{'queue': 'mail', 'status': 'ok'}).inc(
          2);
      jobs.inc(
        labels: const <String, String>{
          'queue': 'line\nbreak',
          'status': 'err"\\1',
        },
        by: 1.5,
      );

      expect(
        () => jobs.inc(by: -1),
        throwsArgumentError,
      );
      expect(
        () => jobs.inc(by: double.nan),
        throwsArgumentError,
      );

      final workers = registry.gauge(
        name: 'app_workers_active',
        help: 'Currently active workers',
        labelNames: const <String>['pool'],
      );
      final defaultPool = workers.labels(const <String, String>{'pool': 'cpu'});
      defaultPool.set(5);
      defaultPool.inc(2);
      defaultPool.dec(3);
      expect(defaultPool.value, equals(4));

      final latency = registry.histogram(
        name: 'app_task_duration_seconds',
        help: 'Task duration histogram',
        labelNames: const <String>['op'],
        // Intentionally unsorted + duplicate to verify canonical sorting.
        buckets: const <double>[0.5, 0.1, 0.5, 1.0],
      );
      latency.observe(0.05, labels: const <String, String>{'op': 'sync'});
      latency.labels(const <String, String>{'op': 'sync'}).observe(0.25);
      latency.observe(2.0, labels: const <String, String>{'op': 'sync'});

      final output = registry.exportText();

      expect(
        output,
        contains(
          '# HELP app_jobs_total Total jobs processed with "quotes"\\nand slashes \\\\',
        ),
      );
      expect(output, contains('# TYPE app_jobs_total counter'));
      expect(
        output,
        contains('app_jobs_total{queue="mail",status="ok"} 3'),
      );
      expect(
        output,
        contains(
          r'app_jobs_total{queue="line\nbreak",status="err\"\\1"} 1.5',
        ),
      );

      expect(output, contains('# TYPE app_workers_active gauge'));
      expect(output, contains('app_workers_active{pool="cpu"} 4'));

      expect(output, contains('# TYPE app_task_duration_seconds histogram'));
      expect(
        output,
        contains('app_task_duration_seconds_bucket{op="sync",le="0.1"} 1'),
      );
      expect(
        output,
        contains('app_task_duration_seconds_bucket{op="sync",le="0.5"} 2'),
      );
      expect(
        output,
        contains('app_task_duration_seconds_bucket{op="sync",le="1"} 2'),
      );
      expect(
        output,
        contains('app_task_duration_seconds_bucket{op="sync",le="+Inf"} 3'),
      );
      expect(output, contains('app_task_duration_seconds_sum{op="sync"} 2.3'));
      expect(output, contains('app_task_duration_seconds_count{op="sync"} 3'));
    });

    test('enforces metric name/type consistency and supports reset', () {
      final registry = PrometheusRegistry();
      final hits = registry.counter(name: 'hits_total', help: 'Total hits');
      hits.inc();

      expect(
        () => registry.gauge(name: 'hits_total', help: 'Collision'),
        throwsStateError,
      );

      hits.reset();
      expect(hits.value(), equals(0));
    });
  });

  group('httpMetricsMiddleware and enablePrometheusEndpoint', () {
    test(
        'records bounded route patterns, status codes, durations, in-flight gauge, and serves /metrics',
        () async {
      final gate = Completer<void>();
      final entered = Completer<void>();

      final app = Zest(handleSignals: false)..enablePrometheusEndpoint();

      app.get(
        '/users/:id',
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'id': req.param('id'),
        }),
      );
      app.get('/slow', (ZestRequest req) async {
        if (!entered.isCompleted) {
          entered.complete();
        }
        await gate.future;
        return ZestResponse.text('done');
      });
      app.get('/boom', (ZestRequest req) {
        throw BadRequestException(message: 'Invalid payload');
      });

      final res1 = await app.request(path: '/users/101');
      final res2 = await app.request(path: '/users/202');
      final resErr = await app.request(path: '/boom');

      expect(res1.statusCode, equals(200));
      expect(res2.statusCode, equals(200));
      expect(resErr.statusCode, equals(400));

      // Verify in-flight gauge reflects an active concurrent request.
      final slowFuture = app.request(path: '/slow');
      await entered.future;

      final duringRes = await app.request(path: '/metrics');
      expect(duringRes.statusCode, equals(200));
      expect(
        duringRes.header('content-type'),
        equals(PrometheusRegistry.contentType),
      );
      // Either 1 (/slow) or 2 (/slow + /metrics depending on gauge order); check >= 1.
      expect(
        duringRes.bodyText,
        contains('zest_http_requests_in_flight{method="GET"}'),
      );
      final inFlightMatch = RegExp(
        r'zest_http_requests_in_flight\{method="GET"\} (\d+)',
      ).firstMatch(duringRes.bodyText);
      expect(inFlightMatch, isNotNull);
      expect(int.parse(inFlightMatch!.group(1)!), greaterThanOrEqualTo(1));

      gate.complete();
      final slowRes = await slowFuture;
      expect(slowRes.statusCode, equals(200));

      final afterRes = await app.request(path: '/metrics');
      expect(afterRes.statusCode, equals(200));
      final body = afterRes.bodyText;

      // Bounded route label uses template '/users/:id' instead of '/users/101'.
      expect(
        body,
        contains(
          'zest_http_requests_total{method="GET",route="/users/:id",status="200"} 2',
        ),
      );
      expect(body, isNot(contains('/users/101')));
      expect(body, isNot(contains('/users/202')));
      expect(
        body,
        contains(
          'zest_http_requests_total{method="GET",route="/boom",status="400"} 1',
        ),
      );
      expect(
        body,
        contains(
          'zest_http_request_duration_seconds_count{method="GET",route="/users/:id"} 2',
        ),
      );
      expect(
        body,
        contains('zest_http_requests_in_flight{method="GET"} 1'),
      );

      final inFlightGauge = app.container.get<PrometheusRegistry>().gauge(
        name: 'zest_http_requests_in_flight',
        help: 'Current number of in-flight HTTP requests',
        labelNames: const <String>['method'],
      );
      expect(
        inFlightGauge.value(labels: const <String, String>{'method': 'GET'}),
        equals(0),
      );
    });
  });
}
