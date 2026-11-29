import 'dart:async';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _CounterService {
  _CounterService(this.id);
  final int id;
}

class _DbClient {
  _DbClient(this.label);
  final String label;
}

class _RequestContext implements Disposable {
  _RequestContext(this.requestId, this.log);

  final String requestId;
  final List<String> log;
  bool disposed = false;

  @override
  void dispose() {
    disposed = true;
    log.add('dispose:$requestId');
  }
}

class _AsyncResource implements AsyncDisposable {
  _AsyncResource(this.name, this.log, {this.failOnDispose = false});

  final String name;
  final List<String> log;
  final bool failOnDispose;

  @override
  Future<void> dispose() async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (failOnDispose) {
      throw StateError('Failed disposing $name');
    }
    log.add('async_dispose:$name');
  }
}

class _SyncResource implements Disposable {
  _SyncResource(this.name, this.log);

  final String name;
  final List<String> log;

  @override
  void dispose() {
    log.add('sync_dispose:$name');
  }
}

class _ServiceA {
  _ServiceA(this.b);
  final _ServiceB b;
}

class _ServiceB {
  _ServiceB(this.a);
  final _ServiceA a;
}

class _ScopedCycleA {
  _ScopedCycleA(this.b);
  final _ScopedCycleB b;
}

class _ScopedCycleB {
  _ScopedCycleB(this.a);
  final _ScopedCycleA a;
}

void main() {
  group('ZestContainer singleton, lazy singleton, and factory', () {
    test(
        'resolves eager singletons, lazy singletons once, and transient factories',
        () {
      final container = ZestContainer();
      final eager = _CounterService(1);
      var lazyCalls = 0;
      var factoryCalls = 0;

      container
        ..registerSingleton<_CounterService>(eager)
        ..registerLazySingleton<String>((ZestContainer c) {
          lazyCalls++;
          return 'lazy-${c.get<_CounterService>().id}';
        })
        ..registerFactory<_DbClient>((ZestContainer c) {
          factoryCalls++;
          return _DbClient('conn-$factoryCalls');
        });

      expect(container.isRegistered<_CounterService>(), isTrue);
      expect(container.isRegistered<double>(), isFalse);

      expect(identical(container.get<_CounterService>(), eager), isTrue);
      expect(identical(container.read<_CounterService>(), eager), isTrue);

      expect(lazyCalls, equals(0));
      final firstLazy = container.get<String>();
      final secondLazy = container.get<String>();
      expect(lazyCalls, equals(1));
      expect(firstLazy, equals('lazy-1'));
      expect(identical(firstLazy, secondLazy), isTrue);

      final firstFactory = container.get<_DbClient>();
      final secondFactory = container.get<_DbClient>();
      expect(factoryCalls, equals(2));
      expect(firstFactory.label, equals('conn-1'));
      expect(secondFactory.label, equals('conn-2'));
      expect(identical(firstFactory, secondFactory), isFalse);
    });

    test('supports named registrations isolated by (Type, name)', () {
      final container = ZestContainer()
        ..registerSingleton<_DbClient>(_DbClient('primary'))
        ..registerSingleton<_DbClient>(
          _DbClient('analytics'),
          name: 'analytics',
        )
        ..registerLazySingleton<_DbClient>(
          (ZestContainer c) =>
              _DbClient('replica-of-${c.get<_DbClient>().label}'),
          name: 'replica',
        );

      expect(container.get<_DbClient>().label, equals('primary'));
      expect(
        container.get<_DbClient>(name: 'analytics').label,
        equals('analytics'),
      );
      expect(
        container.get<_DbClient>(name: 'replica').label,
        equals('replica-of-primary'),
      );
      expect(container.isRegistered<_DbClient>(name: 'analytics'), isTrue);
      expect(container.isRegistered<_DbClient>(name: 'missing'), isFalse);
      expect(container.tryGet<_DbClient>(name: 'missing'), isNull);
    });

    test('throws DependencyNotFoundException for unregistered types', () {
      final container = ZestContainer();

      expect(container.tryGet<_DbClient>(), isNull);
      expect(
        () => container.get<_DbClient>(),
        throwsA(
          isA<DependencyNotFoundException>()
              .having((e) => e.type, 'type', _DbClient)
              .having((e) => e.toString(), 'toString', contains('_DbClient')),
        ),
      );
      expect(
        () => container.get<_DbClient>(name: 'analytics'),
        throwsA(
          isA<DependencyNotFoundException>().having(
            (e) => e.message,
            'message',
            contains('analytics'),
          ),
        ),
      );
    });
  });

  group('ZestScope isolation and disposal', () {
    test('isolates scoped instances per request and shares root singletons',
        () async {
      final log = <String>[];
      var requestCounter = 0;

      final container = ZestContainer()
        ..registerSingleton<_DbClient>(_DbClient('shared-pool'))
        ..registerScoped<_RequestContext>((ZestScope scope) {
          requestCounter++;
          final db = scope.get<_DbClient>();
          return _RequestContext('req-$requestCounter:${db.label}', log);
        });

      final scope1 = container.createScope();
      final scope2 = container.createScope();

      final ctx1a = scope1.get<_RequestContext>();
      final ctx1b = scope1.read<_RequestContext>();
      final ctx2 = scope2.get<_RequestContext>();

      expect(identical(ctx1a, ctx1b), isTrue);
      expect(identical(ctx1a, ctx2), isFalse);
      expect(ctx1a.requestId, equals('req-1:shared-pool'));
      expect(ctx2.requestId, equals('req-2:shared-pool'));
      expect(
          identical(scope1.get<_DbClient>(), scope2.get<_DbClient>()), isTrue);

      await scope1.disposeScope();
      expect(scope1.isDisposed, isTrue);
      expect(ctx1a.disposed, isTrue);
      expect(ctx2.disposed, isFalse);
      expect(log, equals(<String>['dispose:req-1:shared-pool']));

      // Idempotent second disposeScope call.
      await scope1.disposeScope();
      expect(log, equals(<String>['dispose:req-1:shared-pool']));

      // Resolving from a disposed scope fails clearly.
      expect(
        () => scope1.get<_RequestContext>(),
        throwsA(isA<ScopedDependencyException>()),
      );

      await scope2.disposeScope();
      expect(ctx2.disposed, isTrue);
      expect(
        log,
        equals(<String>[
          'dispose:req-1:shared-pool',
          'dispose:req-2:shared-pool',
        ]),
      );
    });

    test('throws ScopedDependencyException when resolved on root container',
        () {
      final container = ZestContainer()
        ..registerScoped<_RequestContext>(
          (ZestScope scope) => _RequestContext('req', <String>[]),
        );

      expect(container.tryGet<_RequestContext>(), isNull);
      expect(
        () => container.get<_RequestContext>(),
        throwsA(isA<ScopedDependencyException>()),
      );
    });

    test('supports local scope overrideWith and disposes in reverse order',
        () async {
      final log = <String>[];
      final container = ZestContainer()
        ..registerScoped<_SyncResource>(
          (ZestScope scope) => _SyncResource('scoped', log),
        );

      final scope = container.createScope()
        ..overrideWith<_AsyncResource>(_AsyncResource('override', log));

      scope.get<_SyncResource>();
      await scope.disposeScope();

      expect(
        log,
        equals(<String>[
          'sync_dispose:scoped',
          'async_dispose:override',
        ]),
      );
    });
  });

  group('Circular dependency detection', () {
    test('detects cycles in container factories and reports exact cycle path',
        () {
      final container = ZestContainer()
        ..registerLazySingleton<_ServiceA>(
          (ZestContainer c) => _ServiceA(c.get<_ServiceB>()),
        )
        ..registerLazySingleton<_ServiceB>(
          (ZestContainer c) => _ServiceB(c.get<_ServiceA>()),
        );

      expect(
        () => container.get<_ServiceA>(),
        throwsA(
          isA<CircularDependencyException>()
              .having(
                (e) => e.cycle,
                'cycle',
                equals(<String>['_ServiceA', '_ServiceB', '_ServiceA']),
              )
              .having(
                (e) => e.message,
                'message',
                contains('_ServiceA -> _ServiceB -> _ServiceA'),
              ),
        ),
      );

      // Active chain must be cleaned up after exception.
      container.overrideWith<_ServiceB>(_ServiceB(_ServiceA(_DummyServiceB())));
      expect(container.get<_ServiceA>(), isA<_ServiceA>());
    });

    test('detects cycles across scoped dependencies', () {
      final container = ZestContainer()
        ..registerScoped<_ScopedCycleA>(
          (ZestScope s) => _ScopedCycleA(s.get<_ScopedCycleB>()),
        )
        ..registerScoped<_ScopedCycleB>(
          (ZestScope s) => _ScopedCycleB(s.get<_ScopedCycleA>()),
        );

      final scope = container.createScope();
      expect(
        () => scope.get<_ScopedCycleA>(),
        throwsA(
          isA<CircularDependencyException>().having(
            (e) => e.message,
            'message',
            contains('_ScopedCycleA -> _ScopedCycleB -> _ScopedCycleA'),
          ),
        ),
      );
    });
  });

  group('Disposal ordering, overrideWith, and reset', () {
    test('disposes singletons in reverse creation order and handles errors',
        () async {
      final log = <String>[];
      final container = ZestContainer()
        ..registerSingleton<_SyncResource>(_SyncResource('first', log))
        ..registerLazySingleton<_AsyncResource>(
          (ZestContainer c) => _AsyncResource(
            'failing',
            log,
            failOnDispose: true,
          ),
        )
        ..registerSingleton<_RequestContext>(
          _RequestContext('second', log),
        );

      // Instantiate lazy singleton AFTER 'second' so creation order is:
      // first -> second -> failing.
      container.get<_AsyncResource>();

      await expectLater(container.dispose(), throwsStateError);

      // Even though 'failing' threw, 'second' and 'first' were still disposed.
      expect(
        log,
        equals(<String>[
          'dispose:second',
          'sync_dispose:first',
        ]),
      );
    });

    test('overrideWith replaces existing registrations and reset clears all',
        () async {
      final log = <String>[];
      final container = ZestContainer()
        ..registerSingleton<_DbClient>(_DbClient('real'))
        ..registerSingleton<_SyncResource>(_SyncResource('res', log));

      container.overrideWith<_DbClient>(_DbClient('mock'));
      expect(container.get<_DbClient>().label, equals('mock'));

      await container.reset();

      expect(log, equals(<String>['sync_dispose:res']));
      expect(container.isRegistered<_DbClient>(), isFalse);
      expect(container.isRegistered<_SyncResource>(), isFalse);
    });
  });
}

class _DummyServiceB implements _ServiceB {
  @override
  _ServiceA get a => throw UnimplementedError();
}
