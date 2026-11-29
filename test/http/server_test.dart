import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _ScopedTracker implements AsyncDisposable {
  _ScopedTracker(this.id, this.disposedIds);

  final int id;
  final List<int> disposedIds;

  @override
  Future<void> dispose() async {
    disposedIds.add(id);
  }
}

class _StartupHook implements ZestLifecycle, Disposable {
  _StartupHook(this.events);

  final List<String> events;

  @override
  void onInit() => events.add('hook:onInit');

  @override
  void onShutdown() => events.add('hook:onShutdown');

  @override
  void dispose() => events.add('hook:dispose');
}

Map<String, dynamic> _decodeJson(String body) =>
    jsonDecode(body) as Map<String, dynamic>;

Future<({int statusCode, HttpHeaders headers, String body, List<int> bytes})>
    _sendRequest(
  HttpClient client,
  String method,
  int port,
  String path, {
  Object? body,
  Map<String, String>? headers,
}) async {
  final uri = Uri.parse('http://127.0.0.1:$port$path');
  final request = await client.openUrl(method, uri);
  if (headers != null) {
    headers.forEach(request.headers.set);
  }
  if (body is String) {
    request.write(body);
  } else if (body is List<int>) {
    request.add(body);
  }
  final response = await request.close();
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  final rawBytes = builder.takeBytes();
  return (
    statusCode: response.statusCode,
    headers: response.headers,
    body: utf8.decode(rawBytes),
    bytes: rawBytes,
  );
}

void main() {
  group('Zest live HTTP server end-to-end', () {
    test('handles routing, request parsing, scopes, errors, and shutdown',
        () async {
      final events = <String>[];
      final disposedScopes = <int>[];
      var scopeSeq = 0;

      final app = Zest(
        config: ZestConfig.empty(
          overrides: const <String, String>{'SHUTDOWN_TIMEOUT_MS': '2000'},
        ),
        handleSignals: false,
      );

      app
        ..registerSingleton<_StartupHook>(_StartupHook(events))
        ..registerSingleton<String>('zest-app')
        ..registerScoped<_ScopedTracker>((ZestScope scope) {
          scopeSeq++;
          return _ScopedTracker(scopeSeq, disposedScopes);
        })
        ..get('/health', (ZestRequest req) {
          expect(req.container.get<String>(), equals('zest-app'));
          final tracker = req.scope.get<_ScopedTracker>();
          return ZestResponse.json(<String, dynamic>{
            'status': 'ok',
            'scopeId': tracker.id,
          });
        })
        ..group('/api/v1', (ZestRouteGroup api) {
          api
            ..get('/users/:id', (ZestRequest req) {
              return ZestResponse.json(<String, dynamic>{
                'id': req.param('id'),
                'filter': req.query('filter'),
                'tags': req.queryAll('tag'),
                'trace': req.header('x-trace'),
              });
            })
            ..post('/echo-object', (ZestRequest req) async {
              final json = await req.readJsonObject();
              // Verify body caching allows re-reading raw bytes/string safely.
              final text = await req.readAsString();
              expect(text, isNotEmpty);
              return ZestResponse.json(json, statusCode: 201);
            })
            ..post('/echo-list', (ZestRequest req) async {
              final list = await req.readJsonList();
              return ZestResponse.json(<String, dynamic>{'items': list});
            })
            ..put('/bytes', (ZestRequest req) async {
              final bytes = await req.readBytes();
              return ZestResponse.bytes(bytes,
                  contentType: 'application/x-raw');
            })
            ..patch('/missing-param', (ZestRequest req) {
              return ZestResponse.text(req.param('requiredId'));
            })
            ..delete('/items/:id', (ZestRequest req) {
              return ZestResponse.empty();
            })
            ..options('/items/:id', (ZestRequest req) {
              return ZestResponse.empty(statusCode: 204)
                  .setHeader('X-Allowed', 'DELETE, OPTIONS');
            })
            ..get('/stream', (ZestRequest req) {
              return ZestResponse.stream(
                Stream<List<int>>.fromIterable(<List<int>>[
                  utf8.encode('hello '),
                  utf8.encode('stream'),
                ]),
                contentType: 'text/plain; charset=utf-8',
              );
            })
            ..get('/crash', (ZestRequest req) {
              throw StateError('sensitive internal failure');
            });
        });

      await app.listen(host: '127.0.0.1', port: 0, maxBodyBytes: 64);
      final port = app.port!;
      expect(events, equals(<String>['hook:onInit']));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1. Scoped dependency resolved & disposed after request.
      final health1 = await _sendRequest(client, 'GET', port, '/health');
      expect(health1.statusCode, equals(200));
      expect(
        _decodeJson(health1.body),
        equals(<String, dynamic>{'status': 'ok', 'scopeId': 1}),
      );
      await pumpEventQueue();
      expect(disposedScopes, equals(<int>[1]));

      final health2 = await _sendRequest(client, 'GET', port, '/health');
      expect(
        _decodeJson(health2.body),
        equals(<String, dynamic>{'status': 'ok', 'scopeId': 2}),
      );
      await pumpEventQueue();
      expect(disposedScopes, equals(<int>[1, 2]));

      // 2. Path params, query params (single + multi), and headers.
      final userRes = await _sendRequest(
        client,
        'GET',
        port,
        '/api/v1/users/u_99?filter=active&tag=a&tag=b',
        headers: const <String, String>{'X-Trace': 'trace-7'},
      );
      expect(userRes.statusCode, equals(200));
      expect(
        jsonDecode(userRes.body),
        equals(<String, dynamic>{
          'id': 'u_99',
          'filter': 'active',
          'tags': <String>['a', 'b'],
          'trace': 'trace-7',
        }),
      );

      // 3. JSON object, JSON array, and malformed JSON -> 400.
      final postObj = await _sendRequest(
        client,
        'POST',
        port,
        '/api/v1/echo-object',
        body: '{"hello":"world"}',
      );
      expect(postObj.statusCode, equals(201));
      expect(
        jsonDecode(postObj.body),
        equals(<String, dynamic>{'hello': 'world'}),
      );

      final badJson = await _sendRequest(
        client,
        'POST',
        port,
        '/api/v1/echo-object',
        body: '{invalid-json',
      );
      expect(badJson.statusCode, equals(400));
      expect(_decodeJson(badJson.body)['code'], equals('INVALID_JSON'));

      final wrongRootType = await _sendRequest(
        client,
        'POST',
        port,
        '/api/v1/echo-object',
        body: '[1, 2, 3]',
      );
      expect(wrongRootType.statusCode, equals(400));
      expect(
        _decodeJson(wrongRootType.body)['code'],
        equals('INVALID_JSON_OBJECT'),
      );

      final postList = await _sendRequest(
        client,
        'POST',
        port,
        '/api/v1/echo-list',
        body: '[1, 2]',
      );
      expect(postList.statusCode, equals(200));
      expect(
        jsonDecode(postList.body),
        equals(<String, dynamic>{
          'items': <int>[1, 2],
        }),
      );

      // 4. Binary body & maxBodyBytes enforcement (413).
      final rawBytesRes = await _sendRequest(
        client,
        'PUT',
        port,
        '/api/v1/bytes',
        body: <int>[10, 20, 30],
      );
      expect(rawBytesRes.statusCode, equals(200));
      expect(rawBytesRes.bytes, equals(<int>[10, 20, 30]));

      final tooLargeRes = await _sendRequest(
        client,
        'PUT',
        port,
        '/api/v1/bytes',
        body: List<int>.filled(65, 1),
      );
      expect(tooLargeRes.statusCode, equals(413));
      expect(
        _decodeJson(tooLargeRes.body)['code'],
        equals('PAYLOAD_TOO_LARGE'),
      );

      // 5. Missing required param -> 400.
      final missingParam = await _sendRequest(
        client,
        'PATCH',
        port,
        '/api/v1/missing-param',
      );
      expect(missingParam.statusCode, equals(400));
      expect(
        _decodeJson(missingParam.body)['code'],
        equals('MISSING_PATH_PARAMETER'),
      );

      // 6. Empty 204, OPTIONS, and stream responses.
      final deleteRes = await _sendRequest(
        client,
        'DELETE',
        port,
        '/api/v1/items/5',
      );
      expect(deleteRes.statusCode, equals(204));
      expect(deleteRes.bytes, isEmpty);

      final optionsRes = await _sendRequest(
        client,
        'OPTIONS',
        port,
        '/api/v1/items/5',
      );
      expect(optionsRes.statusCode, equals(204));
      expect(
        optionsRes.headers.value('x-allowed'),
        equals('DELETE, OPTIONS'),
      );

      final streamRes = await _sendRequest(
        client,
        'GET',
        port,
        '/api/v1/stream',
      );
      expect(streamRes.statusCode, equals(200));
      expect(streamRes.body, equals('hello stream'));

      // 7. 404 Not Found and 405 Method Not Allowed with Allow header.
      final notFoundRes = await _sendRequest(
        client,
        'GET',
        port,
        '/does-not-exist',
      );
      expect(notFoundRes.statusCode, equals(404));
      expect(_decodeJson(notFoundRes.body)['code'], equals('NOT_FOUND'));

      final methodNotAllowedRes = await _sendRequest(
        client,
        'POST',
        port,
        '/api/v1/items/5',
      );
      expect(methodNotAllowedRes.statusCode, equals(405));
      expect(
        methodNotAllowedRes.headers.value(HttpHeaders.allowHeader),
        equals('DELETE, OPTIONS'),
      );
      expect(
        _decodeJson(methodNotAllowedRes.body)['code'],
        equals('METHOD_NOT_ALLOWED'),
      );

      // 8. Unhandled non-ZestException returns safe 500 JSON without leak.
      final crashRes = await _sendRequest(
        client,
        'GET',
        port,
        '/api/v1/crash',
      );
      expect(crashRes.statusCode, equals(500));
      expect(crashRes.body, isNot(contains('sensitive internal failure')));
      expect(
        _decodeJson(crashRes.body)['code'],
        equals('INTERNAL_SERVER_ERROR'),
      );

      // 9. Graceful shutdown closes server, runs onShutdown, and disposes.
      await app.shutdown();
      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(app.server, isNull);
      expect(
        events,
        equals(<String>[
          'hook:onInit',
          'hook:onShutdown',
          'hook:dispose',
        ]),
      );
    });
  });
}
