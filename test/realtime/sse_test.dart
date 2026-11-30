import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('SseEvent wire serialization', () {
    test('formats id, event, retry, and multi-line data strictly per SSE spec',
        () {
      final full = SseEvent(
        id: 'evt-42',
        event: 'order_updated',
        retry: const Duration(seconds: 3),
        data: 'line 1\nline 2\r\nline 3\rline 4',
      );

      expect(
        full.format(),
        equals(
          'id: evt-42\n'
          'event: order_updated\n'
          'retry: 3000\n'
          'data: line 1\n'
          'data: line 2\n'
          'data: line 3\n'
          'data: line 4\n\n',
        ),
      );

      final simple = SseEvent(data: 'ping');
      expect(simple.format(), equals('data: ping\n\n'));

      final jsonEvent = SseEvent.json(
        <String, dynamic>{'count': 5},
        event: 'stats',
        id: '1',
      );
      expect(
        jsonEvent.format(),
        equals('id: 1\nevent: stats\ndata: {"count":5}\n\n'),
      );
    });

    test('validates against CR/LF header injection and negative retry', () {
      expect(
        () => SseEvent(data: 'ok', id: 'bad\nid'),
        throwsArgumentError,
      );
      expect(
        () => SseEvent(data: 'ok', event: 'bad\revent'),
        throwsArgumentError,
      );
      expect(
        () => SseEvent(data: 'ok', retry: const Duration(milliseconds: -5)),
        throwsArgumentError,
      );
    });
  });

  group('SSE live HTTP streaming and SseBroadcaster', () {
    test(
        'req.sse streams SSE headers, events, and periodic keep-alive comments',
        () async {
      final app = Zest(handleSignals: false);

      app.get('/stream', (ZestRequest req) {
        final events = Stream<SseEvent>.fromIterable(<SseEvent>[
          SseEvent(id: '1', event: 'hello', data: 'first\nsecond'),
        ]).asyncExpand((SseEvent first) async* {
          yield first;
          await Future<void>.delayed(const Duration(milliseconds: 55));
          yield SseEvent(id: '2', data: 'done');
        });

        return req.sse(
          events,
          keepAliveInterval: const Duration(milliseconds: 20),
        );
      });

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      final request = await client.get('127.0.0.1', app.port!, '/stream');
      final response = await request.close();

      expect(response.statusCode, equals(HttpStatus.ok));
      expect(
        response.headers.value(HttpHeaders.contentTypeHeader),
        equals('text/event-stream; charset=utf-8'),
      );
      expect(
        response.headers.value(HttpHeaders.cacheControlHeader),
        equals('no-cache'),
      );
      expect(
        response.headers.value(HttpHeaders.connectionHeader),
        equals('keep-alive'),
      );

      final body = await utf8.decodeStream(response);
      expect(
        body,
        contains('id: 1\nevent: hello\ndata: first\ndata: second\n\n'),
      );
      expect(body, contains(': keep-alive\n\n'));
      expect(body, contains('id: 2\ndata: done\n\n'));
    });

    test(
        'SseBroadcaster delivers live events to multiple clients, removes dropped clients, and closes cleanly on shutdown',
        () async {
      final app = Zest(
        config: ZestConfig(overrides: <String, String>{
          'SHUTDOWN_TIMEOUT_MS': '2000',
        }),
        handleSignals: false,
      );
      final broadcaster = SseBroadcaster(
        defaultRetry: const Duration(milliseconds: 1500),
        keepAliveInterval: const Duration(milliseconds: 25),
      );
      app.registerSingleton<SseBroadcaster>(broadcaster);

      app.get('/events', (ZestRequest req) => broadcaster.connect(req));

      await app.listen(port: 0);
      final client1 = HttpClient();
      final client2 = HttpClient();
      addTearDown(() async {
        client1.close(force: true);
        client2.close(force: true);
        await app.shutdown();
      });

      // Open two concurrent SSE subscribers. Headers arrive immediately even
      // before any published event because flushBeforeStream is enabled.
      final req1 = await client1.get('127.0.0.1', app.port!, '/events');
      final res1 = await req1.close();
      final req2 = await client2.get('127.0.0.1', app.port!, '/events');
      final res2 = await req2.close();

      final chunks1 = <String>[];
      final chunks2 = <String>[];
      final done2 = Completer<void>();

      final sub1 = res1.transform(utf8.decoder).listen(chunks1.add);
      final sub2 = res2.transform(utf8.decoder).listen(
        chunks2.add,
        onDone: () {
          if (!done2.isCompleted) {
            done2.complete();
          }
        },
      );
      addTearDown(() async {
        await sub1.cancel();
        await sub2.cancel();
      });

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(broadcaster.clientCount, equals(2));

      // Broadcast an event to both subscribers.
      final delivered1 = broadcaster.publishJson(
        'order',
        <String, dynamic>{'id': 101, 'status': 'packed'},
        id: 'e-1',
      );
      expect(delivered1, equals(2));
      await Future<void>.delayed(const Duration(milliseconds: 25));

      expect(chunks1.join(), contains('retry: 1500\ndata: \n\n'));
      expect(
        chunks1.join(),
        contains(
            'id: e-1\nevent: order\ndata: {"id":101,"status":"packed"}\n\n'),
      );
      expect(
        chunks2.join(),
        contains(
            'id: e-1\nevent: order\ndata: {"id":101,"status":"packed"}\n\n'),
      );

      // Disconnect client1; keep-alive / write detects broken socket and drops client1.
      await sub1.cancel();
      client1.close(force: true);
      for (var i = 0; i < 20 && broadcaster.clientCount > 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(broadcaster.clientCount, equals(1));

      final delivered2 = broadcaster.publish(
        SseEvent(id: 'e-2', event: 'order', data: 'shipped'),
      );
      expect(delivered2, equals(1));
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(
          chunks2.join(), contains('id: e-2\nevent: order\ndata: shipped\n\n'));

      // Graceful shutdown must close remaining SSE streams without timing out.
      await app.shutdown();
      await done2.future.timeout(const Duration(seconds: 2));
      expect(app.shutdownTimedOut, isFalse);
      expect(broadcaster.clientCount, equals(0));
      expect(broadcaster.isClosed, isTrue);
    });
  });
}
