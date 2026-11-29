import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

Map<String, dynamic> _decodeJson(String body) =>
    jsonDecode(body) as Map<String, dynamic>;

Future<({int statusCode, HttpHeaders headers, String body})> _send(
  HttpClient client,
  String method,
  int port,
  String path, {
  Object? body,
  Map<String, String>? headers,
  bool chunked = false,
}) async {
  final uri = Uri.parse('http://127.0.0.1:$port$path');
  final request = await client.openUrl(method, uri);
  if (headers != null) {
    headers.forEach(request.headers.set);
  }
  if (body is String) {
    if (!chunked) {
      final bytes = utf8.encode(body);
      request.contentLength = bytes.length;
      request.add(bytes);
    } else {
      request.write(body);
    }
  } else if (body is List<int>) {
    if (!chunked) {
      request.contentLength = body.length;
    }
    request.add(body);
  }
  final response = await request.close();
  final rawBody = await utf8.decodeStream(response);
  return (
    statusCode: response.statusCode,
    headers: response.headers,
    body: rawBody,
  );
}

void main() {
  group('Middleware ordering and context propagation', () {
    test(
        'executes global -> group -> nested group -> route and unwinds reverse',
        () async {
      final trace = <String>[];

      ZestMiddleware record(String name) {
        return (ZestRequest req, ZestNext next) async {
          trace.add('enter:$name');
          final res = await next(req);
          trace.add('exit:$name');
          return res.addHeader('X-Trace', name);
        };
      }

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(record('global1'))
        ..use(record('global2'))
        ..group('/api', (ZestRouteGroup api) {
          api
            ..use(record('group_api'))
            ..group('/v1', (ZestRouteGroup v1) {
              v1
                ..use(record('group_v1'))
                ..get(
                  '/items',
                  (ZestRequest req) {
                    trace.add('handler');
                    return ZestResponse.text('ok');
                  },
                  middlewares: <ZestMiddleware>[record('route')],
                );
            });
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final res = await _send(client, 'GET', app.port!, '/api/v1/items');
      expect(res.statusCode, equals(200));
      expect(res.body, equals('ok'));
      expect(
        trace,
        equals(<String>[
          'enter:global1',
          'enter:global2',
          'enter:group_api',
          'enter:group_v1',
          'enter:route',
          'handler',
          'exit:route',
          'exit:group_v1',
          'exit:group_api',
          'exit:global2',
          'exit:global1',
        ]),
      );
      expect(
        res.headers.value('x-trace'),
        equals('route, group_v1, group_api, global2, global1'),
      );
    });

    test('isolates context values and propagates requestId per request',
        () async {
      final seenRequestIds = <String>[];

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use((ZestRequest req, ZestNext next) async {
          req.setValue<String>('actor', req.header('x-actor') ?? 'anon');
          seenRequestIds.add(req.requestId);
          final res = await next(req);
          return res.setHeader('X-Request-Id', req.requestId);
        })
        ..get('/me', (ZestRequest req) {
          expect(
            req.getValue<String>(ZestRequest.requestIdKey),
            equals(req.requestId),
          );
          expect(req.getValue<int>('missing'), isNull);
          expect(() => req.requireValue<int>('missing'), throwsStateError);
          expect(() => req.requireValue<int>('actor'), throwsStateError);

          return ZestResponse.json(<String, dynamic>{
            'actor': req.requireValue<String>('actor'),
            'requestId': req.requestId,
          });
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final r1 = await _send(
        client,
        'GET',
        app.port!,
        '/me',
        headers: const <String, String>{
          'X-Request-Id': 'custom-req-1',
          'X-Actor': 'alice',
        },
      );
      final r2 = await _send(client, 'GET', app.port!, '/me');

      expect(_decodeJson(r1.body)['requestId'], equals('custom-req-1'));
      expect(_decodeJson(r1.body)['actor'], equals('alice'));
      expect(r1.headers.value('x-request-id'), equals('custom-req-1'));

      final generatedId = _decodeJson(r2.body)['requestId'] as String;
      expect(generatedId, isNotEmpty);
      expect(generatedId, isNot(equals('custom-req-1')));
      expect(_decodeJson(r2.body)['actor'], equals('anon'));
      expect(seenRequestIds, equals(<String>['custom-req-1', generatedId]));
    });
  });

  group('Built-in middlewares', () {
    test(
        'recoverMiddleware and loggingMiddleware handle ZestException and panics',
        () async {
      final logs = <String>[];
      final recoveredErrors = <Object>[];

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(loggingMiddleware(sink: logs.add))
        ..use(
          recoverMiddleware(
            onError: (Object error, StackTrace st) {
              recoveredErrors.add(error);
            },
          ),
        )
        ..get('/boom', (ZestRequest req) {
          throw StateError('unexpected crash');
        })
        ..get('/forbidden', (ZestRequest req) {
          throw ForbiddenException(message: 'Admin only');
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final boomRes = await _send(
        client,
        'GET',
        app.port!,
        '/boom',
        headers: const <String, String>{'X-Request-Id': 'req-boom'},
      );
      expect(boomRes.statusCode, equals(500));
      expect(boomRes.body, isNot(contains('unexpected crash')));
      expect(
        _decodeJson(boomRes.body)['code'],
        equals('INTERNAL_SERVER_ERROR'),
      );
      expect(recoveredErrors, hasLength(1));
      expect(logs.first, contains('[req-boom] GET /boom -> 500'));

      final forbiddenRes = await _send(
        client,
        'GET',
        app.port!,
        '/forbidden',
        headers: const <String, String>{'X-Request-Id': 'req-403'},
      );
      expect(forbiddenRes.statusCode, equals(403));
      expect(_decodeJson(forbiddenRes.body)['code'], equals('FORBIDDEN'));
      expect(logs.last, contains('[req-403] GET /forbidden -> 403'));
    });

    test('loggingMiddleware supports structured jsonFormat', () async {
      final logs = <String>[];

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(loggingMiddleware(sink: logs.add, jsonFormat: true))
        ..get('/ok', (ZestRequest req) => ZestResponse.text('ok'));

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      await _send(
        client,
        'GET',
        app.port!,
        '/ok',
        headers: const <String, String>{'X-Request-Id': 'log-json-1'},
      );

      final parsed = _decodeJson(logs.single);
      expect(parsed['requestId'], equals('log-json-1'));
      expect(parsed['method'], equals('GET'));
      expect(parsed['path'], equals('/ok'));
      expect(parsed['statusCode'], equals(200));
      expect(parsed['durationMs'], isA<int>());
    });

    test('corsMiddleware handles OPTIONS preflight and allowed origin headers',
        () async {
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(
          corsMiddleware(
            allowedOrigins: const <String>['https://app.zest.dev'],
            allowedMethods: const <String>['GET', 'POST'],
            allowedHeaders: const <String>['Content-Type', 'Authorization'],
            exposedHeaders: const <String>['X-Request-Id'],
            allowCredentials: true,
            maxAgeSeconds: 3600,
          ),
        )
        ..get('/data', (ZestRequest req) => ZestResponse.json({'ok': true}));

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final preflight = await _send(
        client,
        'OPTIONS',
        app.port!,
        '/data',
        headers: const <String, String>{'Origin': 'https://app.zest.dev'},
      );
      expect(preflight.statusCode, equals(204));
      expect(
        preflight.headers.value('access-control-allow-origin'),
        equals('https://app.zest.dev'),
      );
      expect(
        preflight.headers.value('access-control-allow-methods'),
        equals('GET, POST'),
      );
      expect(
        preflight.headers.value('access-control-allow-headers'),
        equals('Content-Type, Authorization'),
      );
      expect(
        preflight.headers.value('access-control-allow-credentials'),
        equals('true'),
      );
      expect(preflight.headers.value('access-control-max-age'), equals('3600'));
      expect(preflight.headers.value('vary'), contains('Origin'));

      final allowedGet = await _send(
        client,
        'GET',
        app.port!,
        '/data',
        headers: const <String, String>{'Origin': 'https://app.zest.dev'},
      );
      expect(allowedGet.statusCode, equals(200));
      expect(
        allowedGet.headers.value('access-control-allow-origin'),
        equals('https://app.zest.dev'),
      );
      expect(
        allowedGet.headers.value('access-control-expose-headers'),
        equals('X-Request-Id'),
      );

      final disallowedGet = await _send(
        client,
        'GET',
        app.port!,
        '/data',
        headers: const <String, String>{'Origin': 'https://evil.example'},
      );
      expect(disallowedGet.statusCode, equals(200));
      expect(
        disallowedGet.headers.value('access-control-allow-origin'),
        isNull,
      );
    });

    test('rateLimitMiddleware allows up to maxRequests and returns 429 after',
        () async {
      var now = DateTime.utc(2026, 1, 1, 12, 0, 0);

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(recoverMiddleware())
        ..use(
          rateLimitMiddleware(
            maxRequests: 2,
            window: const Duration(seconds: 30),
            keyResolver: (ZestRequest req) =>
                req.header('x-api-key') ?? 'anonymous',
            clock: () => now,
          ),
        )
        ..get('/ping', (ZestRequest req) => ZestResponse.text('pong'));

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final r1 = await _send(
        client,
        'GET',
        app.port!,
        '/ping',
        headers: const <String, String>{'X-Api-Key': 'k1'},
      );
      expect(r1.statusCode, equals(200));
      expect(r1.headers.value('x-ratelimit-limit'), equals('2'));
      expect(r1.headers.value('x-ratelimit-remaining'), equals('1'));
      expect(r1.headers.value('x-ratelimit-reset'), isNotNull);

      final r2 = await _send(
        client,
        'GET',
        app.port!,
        '/ping',
        headers: const <String, String>{'X-Api-Key': 'k1'},
      );
      expect(r2.statusCode, equals(200));
      expect(r2.headers.value('x-ratelimit-remaining'), equals('0'));

      // 3rd request for k1 exceeds limit -> 429.
      final r3 = await _send(
        client,
        'GET',
        app.port!,
        '/ping',
        headers: const <String, String>{'X-Api-Key': 'k1'},
      );
      expect(r3.statusCode, equals(429));
      expect(_decodeJson(r3.body)['code'], equals('TOO_MANY_REQUESTS'));
      expect(r3.headers.value(HttpHeaders.retryAfterHeader), equals('30'));

      // Different key k2 is unaffected.
      final otherKey = await _send(
        client,
        'GET',
        app.port!,
        '/ping',
        headers: const <String, String>{'X-Api-Key': 'k2'},
      );
      expect(otherKey.statusCode, equals(200));

      // Advance clock past 30s window -> k1 allowed again.
      now = now.add(const Duration(seconds: 31));
      final r4 = await _send(
        client,
        'GET',
        app.port!,
        '/ping',
        headers: const <String, String>{'X-Api-Key': 'k1'},
      );
      expect(r4.statusCode, equals(200));
      expect(r4.headers.value('x-ratelimit-remaining'), equals('1'));
    });

    test(
        'bodyLimitMiddleware rejects oversized Content-Length and chunked bodies',
        () async {
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )..post(
          '/upload',
          (ZestRequest req) async {
            final text = await req.readAsString();
            return ZestResponse.text(text);
          },
          middlewares: <ZestMiddleware>[bodyLimitMiddleware(10)],
        );

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final okRes = await _send(
        client,
        'POST',
        app.port!,
        '/upload',
        body: '12345',
      );
      expect(okRes.statusCode, equals(200));
      expect(okRes.body, equals('12345'));

      final tooBigKnownLength = await _send(
        client,
        'POST',
        app.port!,
        '/upload',
        body: '12345678901',
      );
      expect(tooBigKnownLength.statusCode, equals(413));
      expect(
        _decodeJson(tooBigKnownLength.body)['code'],
        equals('PAYLOAD_TOO_LARGE'),
      );

      final tooBigChunked = await _send(
        client,
        'POST',
        app.port!,
        '/upload',
        body: '12345678901',
        chunked: true,
      );
      expect(tooBigChunked.statusCode, equals(413));
      expect(
        _decodeJson(tooBigChunked.body)['code'],
        equals('PAYLOAD_TOO_LARGE'),
      );
    });
  });
}
