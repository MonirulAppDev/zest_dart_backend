import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _AuditRepository {
  Future<Map<String, String?>> fetchAuditTrail({required int delayMs}) async {
    await Future<void>.delayed(Duration(milliseconds: delayMs));
    return <String, String?>{
      'requestId': ZestContext.requestId,
      'correlationId': ZestContext.correlationId,
      'tenantId': ZestContext.tenantId,
      'userId': ZestContext.userId,
      'customTag': ZestContext.getValue<String>('customTag'),
    };
  }
}

class _OrderService {
  _OrderService(this._repository);

  final _AuditRepository _repository;

  Future<Map<String, String?>> processOrder({required int delayMs}) async {
    final beforeAwaitTenant = ZestContext.tenantId;
    await Future<void>.delayed(Duration(milliseconds: delayMs));
    ZestContext.setValue<String>(
      'serviceNote',
      'handled:${ZestContext.tenantId ?? 'none'}',
    );

    final repoSnapshot = await _repository.fetchAuditTrail(delayMs: delayMs);
    return <String, String?>{
      ...repoSnapshot,
      'beforeAwaitTenant': beforeAwaitTenant,
      'serviceNote': ZestContext.getValue<String>('serviceNote'),
    };
  }
}

Future<({int statusCode, Map<String, dynamic> json})> _sendJsonRequest(
  HttpClient client,
  int port,
  String method,
  String path, {
  Map<String, String>? headers,
}) async {
  final uri = Uri.parse('http://127.0.0.1:$port$path');
  final request = await client.openUrl(method, uri);
  if (headers != null) {
    headers.forEach(request.headers.set);
  }
  final response = await request.close();
  final bodyText = await utf8.decoder.bind(response).join();
  final decoded = jsonDecode(bodyText) as Map<String, dynamic>;
  return (statusCode: response.statusCode, json: decoded);
}

void main() {
  group('ZestContext unit behavior', () {
    test('returns null outside context zone and throws on require/setValue',
        () {
      expect(ZestContext.current, isNull);
      expect(ZestContext.requestId, isNull);
      expect(ZestContext.correlationId, isNull);
      expect(ZestContext.tenantId, isNull);
      expect(ZestContext.userId, isNull);
      expect(ZestContext.scope, isNull);
      expect(ZestContext.getValue<String>('missing'), isNull);

      expect(
        () => ZestContext.requireCurrent,
        throwsA(
          isA<InternalServerException>().having(
            (InternalServerException e) => e.code,
            'code',
            'MISSING_ZEST_CONTEXT',
          ),
        ),
      );
      expect(
        () => ZestContext.setValue<String>('k', 'v'),
        throwsA(isA<InternalServerException>()),
      );
    });

    test('propagates values across runWith and runSyncWith safely', () async {
      final data = ZestContextData(
        requestId: 'req-sync-1',
        correlationId: 'corr-sync-1',
        tenantId: 'tenant-alpha',
        userId: 'user-99',
        values: <String, Object?>{'region': 'ap-south-1'},
      );

      final syncResult = ZestContext.runSyncWith<String>(data, () {
        expect(ZestContext.requireCurrent, same(data));
        expect(ZestContext.getValue<String>('region'), 'ap-south-1');
        ZestContext.setValue<int>('attempt', 2);
        return '${ZestContext.requestId}:${ZestContext.tenantId}';
      });

      expect(syncResult, 'req-sync-1:tenant-alpha');
      expect(data.getValue<int>('attempt'), 2);
      expect(ZestContext.current, isNull);

      final asyncResult = await ZestContext.runWith<Map<String, String?>>(
        data,
        () async {
          final service = _OrderService(_AuditRepository());
          return service.processOrder(delayMs: 10);
        },
      );

      expect(asyncResult['requestId'], 'req-sync-1');
      expect(asyncResult['correlationId'], 'corr-sync-1');
      expect(asyncResult['tenantId'], 'tenant-alpha');
      expect(asyncResult['userId'], 'user-99');
      expect(asyncResult['serviceNote'], 'handled:tenant-alpha');
      expect(ZestContext.current, isNull);
    });

    test('throws StateError when getValue type disagrees with stored value',
        () {
      final data = ZestContextData(values: <String, Object?>{'count': 42});

      ZestContext.runSyncWith<void>(data, () {
        expect(ZestContext.getValue<int>('count'), 42);
        expect(() => ZestContext.getValue<String>('count'), throwsStateError);
      });
    });

    test('nested runWith zones stay isolated from parent zone context',
        () async {
      final outer = ZestContextData(
        requestId: 'req-outer',
        tenantId: 'tenant-outer',
      );
      final inner = ZestContextData(
        requestId: 'req-inner',
        tenantId: 'tenant-inner',
      );

      await ZestContext.runWith<void>(outer, () async {
        expect(ZestContext.requestId, 'req-outer');
        await ZestContext.runWith<void>(inner, () async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          expect(ZestContext.requestId, 'req-inner');
          expect(ZestContext.tenantId, 'tenant-inner');
        });
        expect(ZestContext.requestId, 'req-outer');
        expect(ZestContext.tenantId, 'tenant-outer');
      });
    });
  });

  group('ZestContext HTTP & middleware integration', () {
    late Zest app;
    late HttpClient client;
    late JwtService jwt;
    late StringBuffer logBuffer;
    late int port;

    setUp(() async {
      logBuffer = StringBuffer();
      final logger = JsonLogger(
        sink: logBuffer,
        minimumLevel: LogLevel.debug,
        serviceName: 'zest-context-test',
      );

      jwt = JwtService(
        const JwtConfig.hs256(
          secret: 'zest-v2-context-test-secret-key-32-chars!',
        ),
      );

      app = Zest(handleSignals: false);
      app.registerSingleton<_AuditRepository>(_AuditRepository());
      app.registerFactory<_OrderService>(
        (ZestContainer c) => _OrderService(c.get<_AuditRepository>()),
      );

      app.use(tenantResolverMiddleware());
      app.use(zestContextMiddleware());

      app.get(
        '/orders/trace',
        middlewares: <ZestMiddleware>[authMiddleware(jwtService: jwt)],
        (ZestRequest req) async {
          final tag = req.query('tag') ?? 'default';
          req.setValue<String>('customTag', tag);

          final delayMs = int.tryParse(req.query('delay') ?? '0') ?? 0;
          final service = req.scope.get<_OrderService>();
          final trace = await service.processOrder(delayMs: delayMs);

          logger.info(
            'Order traced',
            fields: <String, Object?>{'tag': tag},
          );

          return ZestResponse.json(<String, dynamic>{
            ...trace,
            'sameScope': identical(req.scope, ZestContext.scope),
            'reqTenant': req.getValue<String>('tenantId'),
          });
        },
      );

      app.get(
        '/tenant/strict',
        middlewares: <ZestMiddleware>[
          tenantResolverMiddleware(required: true),
        ],
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'tenantId': ZestContext.tenantId,
          'requestTenant': req.getValue<String>('tenantId'),
        }),
      );

      app.get(
        '/tenant/custom',
        middlewares: <ZestMiddleware>[
          tenantResolverMiddleware(
            required: true,
            customResolver: (ZestRequest req) => req.query('org'),
          ),
        ],
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'tenantId': ZestContext.tenantId,
        }),
      );

      await app.listen(host: '127.0.0.1', port: 0);
      port = app.port!;
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await app.shutdown();
    });

    test(
      'isolates requestId, tenantId, userId, and custom values across concurrent requests',
      () async {
        const requestCount = 20;
        final futures =
            List<Future<void>>.generate(requestCount, (int i) async {
          final tenantId = 'tenant-$i';
          final userId = 'user-$i';
          final requestId = 'req-concurrent-$i';
          final correlationId = 'corr-concurrent-$i';
          final tag = 'tag-$i';
          // Reverse stagger so slow earlier requests interleave with fast later ones.
          final delay = ((requestCount - i) % 5) * 8;
          final token = jwt.signToken(subject: userId);

          final res = await _sendJsonRequest(
            client,
            port,
            'GET',
            '/orders/trace?tag=$tag&delay=$delay',
            headers: <String, String>{
              'x-request-id': requestId,
              'x-correlation-id': correlationId,
              'x-tenant-id': tenantId,
              'authorization': 'Bearer $token',
            },
          );

          expect(res.statusCode, HttpStatus.ok);
          expect(res.json['requestId'], requestId);
          expect(res.json['correlationId'], correlationId);
          expect(res.json['tenantId'], tenantId);
          expect(res.json['beforeAwaitTenant'], tenantId);
          expect(res.json['reqTenant'], tenantId);
          expect(res.json['userId'], userId);
          expect(res.json['customTag'], tag);
          expect(res.json['serviceNote'], 'handled:$tenantId');
          expect(res.json['sameScope'], isTrue);
        });

        await Future.wait(futures);

        final logLines = const LineSplitter()
            .convert(logBuffer.toString().trim())
            .map((String line) => jsonDecode(line) as Map<String, dynamic>)
            .toList();
        expect(logLines, hasLength(requestCount));

        for (final entry in logLines) {
          final tag = entry['tag'] as String;
          final index = tag.split('-').last;
          expect(entry['requestId'], 'req-concurrent-$index');
          expect(entry['correlationId'], 'corr-concurrent-$index');
          expect(entry['tenantId'], 'tenant-$index');
          expect(entry['userId'], 'user-$index');
        }
      },
    );

    test(
        'tenantResolverMiddleware enforces required tenant and supports customResolver',
        () async {
      final missingRes = await _sendJsonRequest(
        client,
        port,
        'GET',
        '/tenant/strict',
      );
      expect(missingRes.statusCode, HttpStatus.badRequest);
      expect(missingRes.json['code'], 'MISSING_TENANT_ID');

      final blankRes = await _sendJsonRequest(
        client,
        port,
        'GET',
        '/tenant/strict',
        headers: <String, String>{'x-tenant-id': '   '},
      );
      expect(blankRes.statusCode, HttpStatus.badRequest);

      final validRes = await _sendJsonRequest(
        client,
        port,
        'GET',
        '/tenant/strict',
        headers: <String, String>{'x-tenant-id': '  acme-corp  '},
      );
      expect(validRes.statusCode, HttpStatus.ok);
      expect(validRes.json['tenantId'], 'acme-corp');
      expect(validRes.json['requestTenant'], 'acme-corp');

      final customRes = await _sendJsonRequest(
        client,
        port,
        'GET',
        '/tenant/custom?org=globex',
      );
      expect(customRes.statusCode, HttpStatus.ok);
      expect(customRes.json['tenantId'], 'globex');
    });

    test(
      'zestContextMiddleware initializes context when router runs without ZestServer',
      () async {
        final router = ZestRouter();
        final container = ZestContainer();
        addTearDown(container.dispose);

        router.use(zestContextMiddleware(correlationHeader: 'x-trace-id'));
        router.use(authMiddleware(jwtService: jwt));
        router.get('/direct', (ZestRequest req) {
          expect(ZestContext.current, isNotNull);
          return ZestResponse.json(<String, dynamic>{
            'requestId': ZestContext.requestId,
            'correlationId': ZestContext.correlationId,
            'userId': ZestContext.userId,
          });
        });

        final rawServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => rawServer.close(force: true));

        final pipeline = router.composeGlobal((ZestRequest req) {
          final match = router.match(req.method, req.path) as RouteMatched;
          return match.handler(req);
        });

        final subscription = rawServer.listen((HttpRequest rawReq) async {
          final scope = container.createScope();
          try {
            final zestReq = ZestRequest.fromHttpRequest(rawReq, scope: scope);
            final response = await Future<ZestResponse>.sync(
              () => pipeline(zestReq),
            );
            await response.writeTo(rawReq.response);
          } finally {
            await scope.disposeScope();
          }
        });
        addTearDown(subscription.cancel);

        final token = jwt.signToken(subject: 'standalone-user');
        final res = await _sendJsonRequest(
          client,
          rawServer.port,
          'GET',
          '/direct',
          headers: <String, String>{
            'x-request-id': 'req-direct-1',
            'x-trace-id': 'trace-direct-9',
            'authorization': 'Bearer $token',
          },
        );

        expect(res.statusCode, HttpStatus.ok);
        expect(res.json['requestId'], 'req-direct-1');
        expect(res.json['correlationId'], 'trace-direct-9');
        expect(res.json['userId'], 'standalone-user');
      },
    );
  });
}
