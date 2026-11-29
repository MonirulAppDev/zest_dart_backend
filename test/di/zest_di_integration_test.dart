import 'dart:async';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _DatabaseService implements ZestLifecycle, AsyncDisposable {
  _DatabaseService(this.events);

  final List<String> events;

  @override
  Future<void> onInit() async {
    events.add('db:onInit');
  }

  @override
  Future<void> onShutdown() async {
    events.add('db:onShutdown');
  }

  @override
  Future<void> dispose() async {
    events.add('db:dispose');
  }
}

class _MetricsService implements Disposable {
  _MetricsService(this.events);

  final List<String> events;

  @override
  void dispose() {
    events.add('metrics:dispose');
  }
}

class _RequestTracer implements Disposable {
  _RequestTracer(this.traceId, this.events);

  final String traceId;
  final List<String> events;

  @override
  void dispose() {
    events.add('tracer:dispose:$traceId');
  }
}

class _HangingDisposable implements AsyncDisposable {
  final Completer<void> _completer = Completer<void>();

  @override
  Future<void> dispose() => _completer.future;
}

void main() {
  group('Zest DI application integration', () {
    test('exposes container/di, delegates registrations, and manages lifecycle',
        () async {
      final events = <String>[];
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      );

      expect(identical(app.container, app.di), isTrue);

      final db = _DatabaseService(events);
      var tracerCount = 0;

      app
        ..registerSingleton<_DatabaseService>(db)
        ..registerLazySingleton<_MetricsService>(
          (ZestContainer c) => _MetricsService(events),
        )
        ..registerFactory<String>((ZestContainer c) => 'transient')
        ..registerScoped<_RequestTracer>((ZestScope scope) {
          tracerCount++;
          return _RequestTracer('t$tracerCount', events);
        });

      await app.boot();
      expect(events, equals(<String>['db:onInit']));

      // Resolve lazy singleton and a scoped instance while running.
      app.resolve<_MetricsService>();
      expect(app.read<String>(), equals('transient'));
      expect(app.tryGet<double>(), isNull);

      final scope = app.createScope();
      scope.get<_RequestTracer>();
      await scope.disposeScope();

      await app.shutdown();

      // Lifecycle hooks run onShutdown first, then disposables dispose in
      // reverse creation order (metrics -> db).
      expect(
        events,
        equals(<String>[
          'db:onInit',
          'tracer:dispose:t1',
          'db:onShutdown',
          'metrics:dispose',
          'db:dispose',
        ]),
      );
    });

    test('bounds hanging AsyncDisposable singletons by shutdownTimeout',
        () async {
      final app = Zest(
        config: ZestConfig.empty(
          overrides: const <String, String>{'SHUTDOWN_TIMEOUT_MS': '50'},
        ),
        handleSignals: false,
      )..registerSingleton<_HangingDisposable>(_HangingDisposable());

      await app.boot();

      final stopwatch = Stopwatch()..start();
      await app.shutdown();
      stopwatch.stop();

      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(app.shutdownTimedOut, isTrue);
      expect(app.shutdownErrors, hasLength(1));
      expect(app.shutdownErrors.first.error, isA<TimeoutException>());
      expect(stopwatch.elapsedMilliseconds, lessThan(400));
    });
  });
}
