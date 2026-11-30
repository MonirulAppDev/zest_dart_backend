import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

abstract interface class _GreetingService {
  String greet(String name);
}

class _RealGreetingService implements _GreetingService, AsyncDisposable {
  bool disposed = false;

  @override
  String greet(String name) => 'Hello from real service, $name!';

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

class _FakeGreetingService implements _GreetingService {
  _FakeGreetingService(this.prefix);

  final String prefix;

  @override
  String greet(String name) => '$prefix $name';
}

class _ScopedTracker implements AsyncDisposable {
  _ScopedTracker(this.id, this.disposedIds);

  final String id;
  final List<String> disposedIds;

  @override
  Future<void> dispose() async {
    disposedIds.add(id);
  }
}

class _CreateTaskDto implements ZestValidatable {
  _CreateTaskDto({required this.title});

  factory _CreateTaskDto.fromJson(Map<String, dynamic> json) {
    return _CreateTaskDto(title: json['title'] as String? ?? '');
  }

  final String title;

  @override
  ValidationResult validate() {
    if (title.trim().length < 3) {
      return ValidationResult(<String, List<String>>{
        'title': <String>['Title must be at least 3 characters.'],
      });
    }
    return ValidationResult.valid;
  }
}

void main() {
  group('Zero-port in-memory app.request & ZestTestClient', () {
    test(
        'handles GET, POST JSON/DTO, binary, query params, path params, middlewares, and scope disposal without binding a port',
        () async {
      final disposedScopes = <String>[];
      var lazyCreated = 0;

      final jwt = JwtService(
        const JwtConfig.hs256(secret: 'test-client-jwt-secret-32-chars!!'),
      );

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.registerDto<_CreateTaskDto>(_CreateTaskDto.fromJson);
      app.registerScoped<_ScopedTracker>(
        (ZestScope scope) {
          final id = 'scope-${++lazyCreated}';
          return _ScopedTracker(id, disposedScopes);
        },
      );

      app.use(tenantResolverMiddleware());
      app.use(loggingMiddleware(sink: (_) {}));

      app.get('/projects/:projectId/tasks', (ZestRequest req) async {
        final tracker = req.scope.get<_ScopedTracker>();
        final tagFromContext = ZestContext.tenantId;
        return ZestResponse.json(<String, dynamic>{
          'projectId': req.param('projectId'),
          'status': req.query('status'),
          'page': req.query('page'),
          'tenant': tagFromContext,
          'customHeader': req.header('x-custom-flag'),
          'trackerId': tracker.id,
        }).setHeader('X-Result-Tag', 'ok');
      });

      app.post(
        '/tasks',
        middlewares: <ZestMiddleware>[authMiddleware(jwtService: jwt)],
        (ZestRequest req) async {
          final dto = await req.bindBody<_CreateTaskDto>();
          return ZestResponse.json(
            <String, dynamic>{
              'createdBy': ZestContext.userId,
              'title': dto.title,
            },
            statusCode: 201,
          );
        },
      );

      app.post('/echo-bytes', (ZestRequest req) async {
        final bytes = await req.readBytes();
        return ZestResponse.bytes(
          Uint8List.fromList(bytes.reversed.toList()),
          contentType: 'application/octet-stream',
        );
      });

      app.get('/items', (ZestRequest req) {
        return ZestResponse.json(<int>[1, 2, 3]);
      });

      app.put(
        '/items/:id',
        (ZestRequest req) async => ZestResponse.json(<String, dynamic>{
          'verb': 'PUT',
          'id': req.param('id'),
          ...(await req.readJsonObject()),
        }),
      );
      app.patch(
        '/items/:id',
        (ZestRequest req) async => ZestResponse.json(<String, dynamic>{
          'verb': 'PATCH',
          'id': req.param('id'),
          ...(await req.readJsonObject()),
        }),
      );
      app.delete(
        '/items/:id',
        (ZestRequest req) => ZestResponse.empty(statusCode: 204),
      );

      // Confirm zero live ports bound.
      expect(app.server, isNull);
      expect(app.port, isNull);

      final getRes = await app.request(
        path: '/projects/prj-7/tasks?status=open',
        queryParameters: <String, String>{'page': '3'},
        headers: <String, String>{
          'X-Tenant-Id': 'acme',
          'X-Custom-Flag': 'enabled',
        },
      );

      getRes.expectStatus(200);
      expect(getRes.header('x-result-tag'), 'ok');
      expect(getRes.headerValues('x-result-tag'), <String>['ok']);
      expect(getRes.jsonMap(), <String, dynamic>{
        'projectId': 'prj-7',
        'status': 'open',
        'page': '3',
        'tenant': 'acme',
        'customHeader': 'enabled',
        'trackerId': 'scope-1',
      });
      expect(disposedScopes, <String>['scope-1']);

      final token = jwt.signToken(subject: 'usr-101');
      final postRes = await app.testClient.post(
        '/tasks',
        headers: <String, String>{'authorization': 'Bearer $token'},
        body: <String, dynamic>{'title': 'Ship Task 16'},
      );
      postRes.expectStatus(201);
      expect(postRes.jsonMap(), <String, dynamic>{
        'createdBy': 'usr-101',
        'title': 'Ship Task 16',
      });

      final invalidDtoRes = await app.testClient.post(
        '/tasks',
        headers: <String, String>{'authorization': 'Bearer $token'},
        body: <String, dynamic>{'title': 'ab'},
      );
      invalidDtoRes.expectStatus(422);
      expect(
        () => invalidDtoRes.expectStatus(200),
        throwsA(isA<AssertionError>()),
      );

      final bytesRes = await app.testClient.post(
        '/echo-bytes',
        body: Uint8List.fromList(<int>[1, 2, 3, 4]),
      );
      bytesRes.expectStatus(200);
      expect(bytesRes.bodyBytes, <int>[4, 3, 2, 1]);

      final listRes = await app.testClient.get('/items');
      listRes.expectStatus(200);
      expect(listRes.jsonList(), <int>[1, 2, 3]);

      final putRes = await app.testClient.put(
        '/items/9',
        body: <String, dynamic>{'name': 'updated'},
      );
      putRes.expectStatus(200);
      expect(putRes.jsonMap()['verb'], 'PUT');
      expect(putRes.jsonMap()['id'], '9');

      final patchRes = await app.testClient.patch(
        '/items/9',
        body: <String, dynamic>{'done': true},
      );
      patchRes.expectStatus(200);
      expect(patchRes.jsonMap()['verb'], 'PATCH');
      expect(patchRes.jsonMap()['done'], isTrue);

      final deleteRes = await app.testClient.delete('/items/9');
      deleteRes.expectStatus(204);
      expect(deleteRes.bodyBytes, isEmpty);

      expect(app.server, isNull);
      expect(app.port, isNull);
    });

    test('runs lifecycle hooks only when runLifecycleHooks is true', () async {
      var initCount = 0;
      var shutdownCount = 0;

      final app = Zest(
        handleSignals: false,
        hooks: <ZestLifecycle>[
          CallbackZestLifecycle(
            onInit: () => initCount++,
            onShutdown: () => shutdownCount++,
          ),
        ],
      );

      app.get('/ping', (ZestRequest req) => ZestResponse.text('pong'));

      final firstRes = await app.request(path: '/ping');
      firstRes.expectStatus(200);
      expect(firstRes.bodyText, 'pong');
      expect(initCount, 0);
      expect(app.state, ZestLifecycleState.created);

      final secondRes = await app.request(
        path: '/ping',
        runLifecycleHooks: true,
      );
      secondRes.expectStatus(200);
      expect(initCount, 1);
      expect(app.state, ZestLifecycleState.running);

      // Subsequent requests with runLifecycleHooks: true should not double-boot.
      final thirdRes = await app.request(
        path: '/ping',
        runLifecycleHooks: true,
      );
      thirdRes.expectStatus(200);
      expect(initCount, 1);

      await app.shutdown();
      expect(shutdownCount, 1);
    });

    test(
        'overrideDependency replaces dependencies cleanly and resetTestOverrides restores originals',
        () async {
      final realGreeting = _RealGreetingService();
      var lazyEvalCount = 0;

      final app = Zest(handleSignals: false);
      app.registerSingleton<_GreetingService>(realGreeting);
      app.registerLazySingleton<String>((ZestContainer _) {
        lazyEvalCount++;
        return 'lazy-real-v1';
      }, name: 'banner');

      app.get('/greet', (ZestRequest req) {
        final service = req.scope.get<_GreetingService>();
        final banner = req.scope.get<String>(name: 'banner');
        final extra = req.scope.tryGet<String>(name: 'test-only');
        return ZestResponse.json(<String, dynamic>{
          'greeting': service.greet('Alice'),
          'banner': banner,
          'extra': extra,
        });
      });

      final baselineRes = await app.request(path: '/greet');
      baselineRes.expectStatus(200);
      expect(baselineRes.jsonMap(), <String, dynamic>{
        'greeting': 'Hello from real service, Alice!',
        'banner': 'lazy-real-v1',
        'extra': null,
      });
      expect(lazyEvalCount, 1);

      // Override multiple times + named + brand-new registration.
      app
        ..overrideDependency<_GreetingService>(
          _FakeGreetingService('Mock1'),
        )
        ..overrideDependency<_GreetingService>(
          _FakeGreetingService('Mock2'),
        )
        ..overrideDependency<String>('override-banner', name: 'banner')
        ..overrideDependency<String>('injected-only', name: 'test-only');

      final overriddenRes = await app.request(path: '/greet');
      overriddenRes.expectStatus(200);
      expect(overriddenRes.jsonMap(), <String, dynamic>{
        'greeting': 'Mock2 Alice',
        'banner': 'override-banner',
        'extra': 'injected-only',
      });

      // Resetting restores original registrations and removes test-only keys.
      app.resetTestOverrides();

      final restoredRes = await app.request(path: '/greet');
      restoredRes.expectStatus(200);
      expect(restoredRes.jsonMap(), <String, dynamic>{
        'greeting': 'Hello from real service, Alice!',
        'banner': 'lazy-real-v1',
        'extra': null,
      });
      expect(lazyEvalCount, 1);

      // Original AsyncDisposable singleton must still dispose cleanly on shutdown.
      await app.shutdown();
      expect(realGreeting.disposed, isTrue);
    });
  });
}
