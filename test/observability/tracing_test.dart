import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('W3C TraceContext parsing and child propagation', () {
    test('parses valid traceparent, normalizes case, and spawns child context',
        () {
      const incoming =
          '00-4BF92F3577B34DA6A3CE929D0E0E4736-00F067AA0BA902B7-01';
      final parsed = TraceContext.tryParseTraceparent(
        incoming,
        traceState: 'rojo=00f067aa0ba902b7,congo=t61rcWkgMzE',
      );

      expect(parsed, isNotNull);
      expect(parsed!.traceId, equals('4bf92f3577b34da6a3ce929d0e0e4736'));
      expect(parsed.spanId, equals('00f067aa0ba902b7'));
      expect(parsed.traceFlags, equals(0x01));
      expect(parsed.isSampled, isTrue);
      expect(
        parsed.traceState,
        equals('rojo=00f067aa0ba902b7,congo=t61rcWkgMzE'),
      );

      final child = parsed.createChild(newSpanId: 'abcdef0123456789');
      expect(child.traceId, equals(parsed.traceId));
      expect(child.spanId, equals('abcdef0123456789'));
      expect(child.traceState, equals(parsed.traceState));
      expect(
        child.toTraceparent(),
        equals('00-4bf92f3577b34da6a3ce929d0e0e4736-abcdef0123456789-01'),
      );
    });

    test('rejects invalid, version ff, and all-zero traceparent headers', () {
      expect(TraceContext.tryParseTraceparent(null), isNull);
      expect(TraceContext.tryParseTraceparent('invalid-header'), isNull);
      expect(
        TraceContext.tryParseTraceparent(
          'ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01',
        ),
        isNull,
      );
      expect(
        TraceContext.tryParseTraceparent(
          '00-00000000000000000000000000000000-00f067aa0ba902b7-01',
        ),
        isNull,
      );
      expect(
        TraceContext.tryParseTraceparent(
          '00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01',
        ),
        isNull,
      );
    });
  });

  group('ZestTracer, tracingMiddleware, and span exporters', () {
    test(
        'correlates incoming W3C traceparent, nested async child spans, ZestContext, and response header',
        () async {
      final exporter = InMemorySpanExporter();
      final tracer = ZestTracer(
        serviceName: 'orders-api',
        exporter: exporter,
      );

      const upstreamTraceId = '4bf92f3577b34da6a3ce929d0e0e4736';
      const upstreamParentSpanId = '00f067aa0ba902b7';
      const incomingHeader = '00-$upstreamTraceId-$upstreamParentSpanId-01';

      String? ctxTraceId;
      String? ctxSpanId;
      String? serverSpanIdInsideHandler;

      final app = Zest(handleSignals: false)
        ..use(zestContextMiddleware())
        ..use(tracingMiddleware(tracer));

      app.get('/orders/:id', (ZestRequest req) async {
        final active = ZestTracer.currentSpan;
        serverSpanIdInsideHandler = active?.context.spanId;
        ctxTraceId = ZestContext.current?.getValue<String>('traceId');
        ctxSpanId = ZestContext.current?.getValue<String>('spanId');

        final order = await tracer.runInSpan<Map<String, dynamic>>(
          'orders.load_from_db',
          kind: SpanKind.client,
          attributes: const <String, Object?>{'db.system': 'postgresql'},
          (TraceSpan dbSpan) async {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            dbSpan.addEvent('query.executed');
            expect(ZestTracer.currentSpan, same(dbSpan));
            return <String, dynamic>{'id': req.param('id'), 'total': 42};
          },
        );

        // Restores parent server span after child finishes.
        expect(ZestTracer.currentSpan?.context.spanId,
            equals(serverSpanIdInsideHandler));
        return ZestResponse.json(order);
      });

      final res = await app.request(
        path: '/orders/99',
        headers: const <String, String>{
          'traceparent': incomingHeader,
          'tracestate': 'vendor=zest',
        },
      );

      expect(res.statusCode, equals(200));
      expect(ctxTraceId, equals(upstreamTraceId));
      expect(ctxSpanId, equals(serverSpanIdInsideHandler));

      final responseTraceparent = res.header('traceparent');
      expect(responseTraceparent, isNotNull);
      expect(
        responseTraceparent,
        equals('00-$upstreamTraceId-$serverSpanIdInsideHandler-01'),
      );

      expect(exporter.spans, hasLength(2));
      final dbSpans = exporter.findByName('orders.load_from_db');
      final httpSpans = exporter.findByName('GET /orders/99');
      expect(dbSpans, hasLength(1));
      expect(httpSpans, hasLength(1));

      final dbSpan = dbSpans.single;
      final serverSpan = httpSpans.single;

      expect(dbSpan.kind, equals(SpanKind.client));
      expect(dbSpan.context.traceId, equals(upstreamTraceId));
      expect(dbSpan.parentSpanId, equals(serverSpan.context.spanId));
      expect(dbSpan.status.code, equals(SpanStatusCode.ok));
      expect(dbSpan.attributes['db.system'], equals('postgresql'));
      expect(
        dbSpan.events.map((SpanEvent e) => e.name),
        contains('query.executed'),
      );

      expect(serverSpan.kind, equals(SpanKind.server));
      expect(serverSpan.context.traceId, equals(upstreamTraceId));
      expect(serverSpan.parentSpanId, equals(upstreamParentSpanId));
      expect(serverSpan.context.traceState, equals('vendor=zest'));
      expect(serverSpan.attributes['http.route'], equals('/orders/:id'));
      expect(serverSpan.attributes['http.response.status_code'], equals(200));
      expect(serverSpan.attributes['service.name'], equals('orders-api'));
      expect(serverSpan.isEnded, isTrue);
      expect(serverSpan.duration, isNotNull);
    });

    test('records exceptions and exports failed server spans on errors',
        () async {
      final exporter = InMemorySpanExporter();
      final tracer = ZestTracer(serviceName: 'orders-api', exporter: exporter);

      final app = Zest(handleSignals: false)..use(tracingMiddleware(tracer));
      app.get('/fail', (ZestRequest req) {
        throw StateError('database unavailable');
      });

      final res = await app.request(path: '/fail');
      expect(res.statusCode, equals(500));

      expect(exporter.spans, hasLength(1));
      final span = exporter.spans.single;
      expect(span.isEnded, isTrue);
      expect(span.status.code, equals(SpanStatusCode.error));
      expect(span.status.description, contains('database unavailable'));
      expect(
        span.events.map((SpanEvent e) => e.name),
        contains('exception'),
      );
    });

    test('JsonLogSpanExporter emits single-line structured JSON span logs',
        () async {
      final logBuffer = StringBuffer();
      final logger = JsonLogger(sink: logBuffer, serviceName: 'billing-svc');
      final exporter = JsonLogSpanExporter(logger);
      final tracer = ZestTracer(serviceName: 'billing-svc', exporter: exporter);

      await tracer.runInSpan<void>(
        'invoice.render',
        attributes: const <String, Object?>{'invoice.id': 'inv_42'},
        (TraceSpan span) async {
          span.addEvent('pdf.generated');
        },
      );

      final lines = logBuffer
          .toString()
          .trim()
          .split('\n')
          .where((String l) => l.isNotEmpty)
          .toList();
      expect(lines, hasLength(1));

      final decoded = jsonDecode(lines.single) as Map<String, dynamic>;
      expect(decoded['level'], equals('info'));
      expect(decoded['message'], equals('trace.span:invoice.render'));
      expect(decoded['service'], equals('billing-svc'));

      final spanJson = decoded['span'] as Map<String, dynamic>;
      expect(spanJson['name'], equals('invoice.render'));
      expect(
        (spanJson['attributes'] as Map<String, dynamic>)['invoice.id'],
        equals('inv_42'),
      );
      expect(
        ((spanJson['status'] as Map<String, dynamic>)['code']),
        equals('ok'),
      );
    });
  });
}
