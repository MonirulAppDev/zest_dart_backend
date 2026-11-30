import 'package:test/test.dart';
import 'package:zest/zest.dart';

int _doubleNumber(int value) => value * 2;

class _ConfigService {
  const _ConfigService();
}

class _LazyRepo {
  const _LazyRepo();
}

class _RequestUnit {
  const _RequestUnit();
}

void main() {
  group('ZestDiagnostics and /_zest diagnostics endpoints', () {
    test(
        'exposes routes, secret-redacted config, DI lifetimes, and IsolatePool stats',
        () async {
      final config = ZestConfig.empty(
        overrides: const <String, String>{
          'APP_ENV': 'dev',
          'APP_NAME': 'zest-orders',
          'PORT': '8080',
          'DB_PASSWORD': 'my-db-password',
          'JWT_SECRET': 'signing-secret-xyz',
          'STRIPE_API_KEY': 'sk_live_secret',
          'CUSTOM_WEBHOOK_HASH': 'whsec_12345',
          'DATABASE_URL':
              'postgres://zest_user:inline_secret_pw@db.internal:5432/orders',
        },
      );

      final pool = IsolatePool(workerCount: 2);
      addTearDown(pool.dispose);

      // Run two real tasks so completedTasks > 0 and workers are initialized.
      expect(await pool.run(_doubleNumber, 10), equals(20));
      expect(await pool.run(_doubleNumber, 21), equals(42));

      final app = Zest(
        config: config,
        handleSignals: false,
        isolatePool: pool,
      );

      app.container.registerSingleton<_ConfigService>(const _ConfigService());
      app.container.registerLazySingleton<_LazyRepo>(
        (ZestContainer _) => const _LazyRepo(),
      );
      app.container.registerScoped<_RequestUnit>(
        (ZestScope scope) => const _RequestUnit(),
      );

      app.use((ZestRequest req, ZestNext next) => next(req));
      app.get(
        '/public',
        (ZestRequest req) => ZestResponse.text('ok'),
        operationId: 'getPublicHealth',
      );
      app.post(
        '/admin/users',
        (ZestRequest req) =>
            ZestResponse.json(const <String, dynamic>{}, statusCode: 201),
        operationId: 'createAdminUser',
        middlewares: <ZestMiddleware>[
          (ZestRequest req, ZestNext next) => next(req),
        ],
        requiresAuth: true,
        roles: const <String>['admin'],
      );

      app.enableDiagnosticsEndpoints(
        extraSensitiveKeyTerms: const <String>{'webhook_hash'},
      );

      // /_zest/routes
      final routesRes = await app.request(path: '/_zest/routes');
      expect(routesRes.statusCode, equals(200));
      final routesBody = routesRes.jsonMap();
      final routesList =
          (routesBody['routes'] as List<dynamic>).cast<Map<String, dynamic>>();

      final publicRoute = routesList.firstWhere(
        (Map<String, dynamic> r) =>
            r['method'] == 'GET' && r['path'] == '/public',
      );
      expect(publicRoute['routeName'], equals('getPublicHealth'));
      expect(publicRoute['middlewareCount'], equals(1));
      expect(publicRoute['requiresAuth'], isFalse);

      final adminRoute = routesList.firstWhere(
        (Map<String, dynamic> r) =>
            r['method'] == 'POST' && r['path'] == '/admin/users',
      );
      expect(adminRoute['routeName'], equals('createAdminUser'));
      expect(adminRoute['middlewareCount'], equals(2));
      expect(adminRoute['requiresAuth'], isTrue);
      expect(adminRoute['roles'], equals(const <String>['admin']));

      expect(
        routesList
            .any((Map<String, dynamic> r) => r['path'] == '/_zest/system'),
        isTrue,
      );

      // /_zest/config
      final configRes = await app.request(path: '/_zest/config');
      expect(configRes.statusCode, equals(200));
      final configBody = configRes.jsonMap();
      expect(configBody['environment'], equals('dev'));
      final values = configBody['values'] as Map<String, dynamic>;

      expect(values['APP_NAME'], equals('zest-orders'));
      expect(values['PORT'], equals('8080'));
      expect(values['DB_PASSWORD'], equals(ZestDiagnostics.redactedValue));
      expect(values['JWT_SECRET'], equals(ZestDiagnostics.redactedValue));
      expect(values['STRIPE_API_KEY'], equals(ZestDiagnostics.redactedValue));
      expect(
        values['CUSTOM_WEBHOOK_HASH'],
        equals(ZestDiagnostics.redactedValue),
      );
      expect(
        values['DATABASE_URL'],
        equals(
          'postgres://zest_user:${ZestDiagnostics.redactedValue}@db.internal:5432/orders',
        ),
      );

      // /_zest/system
      final systemRes = await app.request(path: '/_zest/system');
      expect(systemRes.statusCode, equals(200));
      final systemBody = systemRes.jsonMap();

      expect(systemBody['environment'], equals('dev'));
      expect(systemBody['isProduction'], isFalse);
      expect(systemBody['routeCount'], equals(routesList.length));

      final poolStats = systemBody['isolatePool'] as Map<String, dynamic>;
      expect(poolStats['workerCount'], equals(2));
      expect(poolStats['isInitialized'], isTrue);
      expect(poolStats['isDisposed'], isFalse);
      expect(poolStats['completedTasks'], equals(2));
      expect(poolStats['failedTasks'], equals(0));

      final deps = (systemBody['dependencies'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final singletonEntry = deps.firstWhere(
        (Map<String, dynamic> d) => d['type'] == '_ConfigService',
      );
      expect(singletonEntry['lifetime'], equals('singleton'));
      expect(singletonEntry['initialized'], isTrue);

      final lazyEntry = deps.firstWhere(
        (Map<String, dynamic> d) => d['type'] == '_LazyRepo',
      );
      expect(lazyEntry['lifetime'], equals('lazySingleton'));
      expect(lazyEntry['initialized'], isFalse);

      final scopedEntry = deps.firstWhere(
        (Map<String, dynamic> d) => d['type'] == '_RequestUnit',
      );
      expect(scopedEntry['lifetime'], equals('scoped'));
      expect(scopedEntry['initialized'], isFalse);
    });

    test(
        'blocks diagnostics endpoints in production with 403 unless exposeInProduction is true',
        () async {
      final prodConfig = ZestConfig.empty(
        overrides: const <String, String>{
          'APP_ENV': 'production',
          'JWT_SECRET': 'prod-top-secret',
        },
      );

      final blockedApp = Zest(config: prodConfig, handleSignals: false)
        ..enableDiagnosticsEndpoints();

      for (final endpoint in const <String>[
        '/_zest/routes',
        '/_zest/config',
        '/_zest/system',
      ]) {
        final res = await blockedApp.request(path: endpoint);
        expect(res.statusCode, equals(403));
        final body = res.jsonMap();
        // ZestJson format: { statusCode, code, message } at root level.
        expect(body['code'], equals('DIAGNOSTICS_DISABLED'));
      }

      final optInApp = Zest(config: prodConfig, handleSignals: false)
        ..enableDiagnosticsEndpoints(exposeInProduction: true);

      final sysRes = await optInApp.request(path: '/_zest/system');
      expect(sysRes.statusCode, equals(200));
      expect(sysRes.jsonMap()['isProduction'], isTrue);

      final cfgRes = await optInApp.request(path: '/_zest/config');
      expect(cfgRes.statusCode, equals(200));
      final cfgValues = cfgRes.jsonMap()['values'] as Map<String, dynamic>;
      expect(cfgValues['JWT_SECRET'], equals(ZestDiagnostics.redactedValue));
    });
  });
}
