import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _DbOptions {
  const _DbOptions({
    required this.url,
    required this.maxConnections,
  });

  final String url;
  final int maxConnections;
}

class _CacheOptions {
  const _CacheOptions({
    required this.prefix,
    required this.ttlSeconds,
  });

  final String prefix;
  final int ttlSeconds;
}

void main() {
  group('ZestOptions & OptionsRegistry', () {
    test('binds strongly-typed options into Zest and ZestContainer DI',
        () async {
      final config = ZestConfig(
        overrides: <String, String>{
          'DB_URL': 'postgres://localhost:5432/zest_v2',
          'DB_MAX_CONNS': '25',
          'CACHE_PREFIX': 'zest_v2:',
          'CACHE_TTL_SECONDS': '120',
        },
      );

      final app = Zest(config: config, handleSignals: false);
      addTearDown(app.shutdown);

      app
        ..configureOptions<_DbOptions>(
          (ZestConfig c) => _DbOptions(
            url: c.getRequiredString('DB_URL'),
            maxConnections: c.getInt('DB_MAX_CONNS', defaultValue: 10) ?? 10,
          ),
          validate: (_DbOptions o) => <String>[
            if (o.maxConnections <= 0) 'DB_MAX_CONNS must be positive.',
          ],
        )
        ..configureOptions<_CacheOptions>(
          (ZestConfig c) => _CacheOptions(
            prefix: c.getString('CACHE_PREFIX', defaultValue: 'app:')!,
            ttlSeconds: c.getInt('CACHE_TTL_SECONDS', defaultValue: 60) ?? 60,
          ),
          validate: (_CacheOptions o) => <String>[
            if (o.ttlSeconds <= 0) 'CACHE_TTL_SECONDS must be positive.',
          ],
        );

      await app.boot();

      final dbFromApp = app.getOptions<_DbOptions>();
      final dbFromResolve = app.resolve<_DbOptions>();
      final dbWrapped = app.resolve<ZestOptions<_DbOptions>>();
      final dbFromContainer = app.container.getOptions<_DbOptions>();

      expect(dbFromApp.url, 'postgres://localhost:5432/zest_v2');
      expect(dbFromApp.maxConnections, 25);
      expect(dbFromResolve, same(dbFromApp));
      expect(dbWrapped.value, same(dbFromApp));
      expect(dbFromContainer, same(dbFromApp));

      final scope = app.createScope();
      addTearDown(scope.disposeScope);
      expect(scope.get<_DbOptions>(), same(dbFromApp));
      expect(scope.get<ZestOptions<_CacheOptions>>().value.prefix, 'zest_v2:');
    });

    test(
        'boot fails fast with OptionsValidationException before lifecycle hooks run',
        () async {
      final config = ZestConfig(
        overrides: <String, String>{
          'DB_URL': 'http://not-postgres',
          'DB_MAX_CONNS': '0',
        },
      );

      var hookInitCalled = false;
      final app = Zest(
        config: config,
        handleSignals: false,
        hooks: <ZestLifecycle>[
          CallbackZestLifecycle(
            onInit: () {
              hookInitCalled = true;
            },
          ),
        ],
      );

      app.configureOptions<_DbOptions>(
        (ZestConfig c) => _DbOptions(
          url: c.getString('DB_URL', defaultValue: '')!,
          maxConnections: c.getInt('DB_MAX_CONNS', defaultValue: 0) ?? 0,
        ),
        validate: (_DbOptions o) => <String>[
          if (!o.url.startsWith('postgres://'))
            'DB_URL must use postgres:// scheme.',
          if (o.maxConnections < 1) 'DB_MAX_CONNS must be >= 1.',
        ],
      );

      await expectLater(
        app.boot(),
        throwsA(
          isA<OptionsValidationException>()
              .having((OptionsValidationException e) => e.optionsType,
                  'optionsType', _DbOptions)
              .having(
            (OptionsValidationException e) => e.errors,
            'errors',
            <String>[
              'DB_URL must use postgres:// scheme.',
              'DB_MAX_CONNS must be >= 1.',
            ],
          ),
        ),
      );

      expect(hookInitCalled, isFalse);
      expect(app.state, ZestLifecycleState.failed);
      expect(app.port, isNull);
    });

    test(
        'listen fails before binding port when binder throws or required env is missing',
        () async {
      final config = ZestConfig.empty();
      final app = Zest(config: config, handleSignals: false);

      app.configureOptions<_DbOptions>(
        (ZestConfig c) => _DbOptions(
          url: c.getRequiredString('DB_URL'),
          maxConnections: 5,
        ),
      );

      await expectLater(
        app.listen(host: '127.0.0.1', port: 0),
        throwsA(
          isA<OptionsValidationException>().having(
            (OptionsValidationException e) => e.optionsType,
            'optionsType',
            _DbOptions,
          ),
        ),
      );

      expect(app.port, isNull);
      expect(app.state, ZestLifecycleState.failed);
    });

    test(
        'respects validateOnStart: false during boot while validateAll still checks',
        () async {
      final config = ZestConfig(
        overrides: <String, String>{
          'CACHE_TTL_SECONDS': '-5',
        },
      );
      final app = Zest(config: config, handleSignals: false);
      addTearDown(app.shutdown);

      app.configureOptions<_CacheOptions>(
        (ZestConfig c) => _CacheOptions(
          prefix: 'lazy:',
          ttlSeconds: c.getInt('CACHE_TTL_SECONDS', defaultValue: 0) ?? 0,
        ),
        validate: (_CacheOptions o) => <String>[
          if (o.ttlSeconds <= 0) 'TTL must be > 0.',
        ],
        validateOnStart: false,
      );

      await app.boot();
      expect(app.state, ZestLifecycleState.running);

      expect(
        () => app.optionsRegistry.validateAll(app.container),
        throwsA(isA<OptionsValidationException>()),
      );
    });
  });
}
