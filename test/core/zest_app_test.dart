import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _RecordingHook implements ZestLifecycle {
  _RecordingHook(
    this.id,
    this.events, {
    this.initDelay = Duration.zero,
    this.shutdownDelay = Duration.zero,
    this.failOnInit = false,
    this.failOnShutdown = false,
  });

  final String id;
  final List<String> events;
  final Duration initDelay;
  final Duration shutdownDelay;
  final bool failOnInit;
  final bool failOnShutdown;

  @override
  Future<void> onInit() async {
    events.add('init:start:$id');
    if (initDelay > Duration.zero) {
      await Future<void>.delayed(initDelay);
    }
    if (failOnInit) {
      throw StateError('Init failed for $id');
    }
    events.add('init:done:$id');
  }

  @override
  Future<void> onShutdown() async {
    events.add('shutdown:start:$id');
    if (shutdownDelay > Duration.zero) {
      await Future<void>.delayed(shutdownDelay);
    }
    if (failOnShutdown) {
      throw StateError('Shutdown failed for $id');
    }
    events.add('shutdown:done:$id');
  }
}

class _HangingHook implements ZestLifecycle {
  _HangingHook(this.events, {this.rejectAfter});

  final List<String> events;
  final Duration? rejectAfter;
  final Completer<void> _completer = Completer<void>();

  @override
  void onInit() {
    events.add('init:hanging');
  }

  @override
  Future<void> onShutdown() {
    events.add('shutdown:hanging:start');
    if (rejectAfter != null) {
      Future<void>.delayed(rejectAfter!, () {
        if (!_completer.isCompleted) {
          _completer.completeError(StateError('Late failure after timeout'));
        }
      });
    }
    return _completer.future;
  }
}

void main() {
  group('Zest sequential init and reverse shutdown', () {
    test('runs onInit() sequentially and onShutdown() in reverse order',
        () async {
      final events = <String>[];
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..register(
          _RecordingHook(
            'A',
            events,
            initDelay: const Duration(milliseconds: 20),
          ),
        )
        ..register(
          _RecordingHook(
            'B',
            events,
            initDelay: const Duration(milliseconds: 10),
          ),
        )
        ..register(_RecordingHook('C', events));

      expect(app.state, equals(ZestLifecycleState.created));
      expect(app.hooks, hasLength(3));

      await app.boot();
      expect(app.state, equals(ZestLifecycleState.running));
      expect(app.isRunning, isTrue);

      await app.shutdown();
      await app.done;
      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(app.isRunning, isFalse);

      expect(
        events,
        equals(<String>[
          'init:start:A',
          'init:done:A',
          'init:start:B',
          'init:done:B',
          'init:start:C',
          'init:done:C',
          'shutdown:start:C',
          'shutdown:done:C',
          'shutdown:start:B',
          'shutdown:done:B',
          'shutdown:start:A',
          'shutdown:done:A',
        ]),
      );
    });

    test('supports start() alias and idempotent shutdown()', () async {
      final events = <String>[];
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )..register(
          CallbackZestLifecycle(
            name: 'db',
            onInit: () => events.add('db:init'),
            onShutdown: () => events.add('db:shutdown'),
          ),
        );

      await app.start();
      await Future.wait(<Future<void>>[
        app.shutdown(),
        app.shutdown(),
      ]);

      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(events, equals(<String>['db:init', 'db:shutdown']));
    });

    test('handles shutdown before boot and rejects invalid state transitions',
        () async {
      final events = <String>[];
      final idle = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )..register(_RecordingHook('A', events));

      await idle.shutdown();
      expect(idle.state, equals(ZestLifecycleState.stopped));
      expect(events, isEmpty);

      final active = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      );
      await active.boot();
      expect(
        () => active.register(const CallbackZestLifecycle()),
        throwsStateError,
      );
      expect(() => active.boot(), throwsStateError);
      await active.shutdown();
    });
  });

  group('Zest rollback and error isolation', () {
    test('rolls back initialized hooks in reverse order when onInit throws',
        () async {
      final events = <String>[];
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..register(_RecordingHook('A', events))
        ..register(_RecordingHook('B', events, failOnInit: true))
        ..register(_RecordingHook('C', events));

      await expectLater(app.boot(), throwsStateError);
      expect(app.state, equals(ZestLifecycleState.failed));
      await app.done;

      expect(
        events,
        equals(<String>[
          'init:start:A',
          'init:done:A',
          'init:start:B',
          'shutdown:start:A',
          'shutdown:done:A',
        ]),
      );
    });

    test('continues shutting down remaining hooks when one hook throws',
        () async {
      final events = <String>[];
      final captured = <ZestLifecycleError>[];

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
        onError: (ZestLifecycle hook, Object error, StackTrace stackTrace) {
          captured.add(
            ZestLifecycleError(
                hook: hook, error: error, stackTrace: stackTrace),
          );
        },
      )
        ..register(_RecordingHook('A', events))
        ..register(_RecordingHook('B', events, failOnShutdown: true))
        ..register(_RecordingHook('C', events));

      await app.boot();
      await app.shutdown();

      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(app.shutdownTimedOut, isFalse);
      expect(app.shutdownErrors, hasLength(1));
      expect(captured, hasLength(1));
      expect(captured.first.error, isA<StateError>());
      expect(
        events,
        equals(<String>[
          'init:start:A',
          'init:done:A',
          'init:start:B',
          'init:done:B',
          'init:start:C',
          'init:done:C',
          'shutdown:start:C',
          'shutdown:done:C',
          'shutdown:start:B',
          'shutdown:start:A',
          'shutdown:done:A',
        ]),
      );
    });
  });

  group('Zest graceful shutdown timeout enforcement', () {
    test('enforces shutdownTimeout when a hook hangs', () async {
      final events = <String>[];
      final app = Zest(
        config: ZestConfig.empty(
          overrides: const <String, String>{'SHUTDOWN_TIMEOUT_MS': '60'},
        ),
        handleSignals: false,
      )
        ..register(_RecordingHook('A', events))
        ..register(
          _HangingHook(
            events,
            rejectAfter: const Duration(milliseconds: 150),
          ),
        )
        ..register(
          _RecordingHook(
            'C',
            events,
            shutdownDelay: const Duration(milliseconds: 15),
          ),
        );

      await app.boot();

      final stopwatch = Stopwatch()..start();
      await app.shutdown();
      stopwatch.stop();

      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(app.shutdownTimedOut, isTrue);
      expect(app.shutdownErrors, hasLength(1));
      expect(app.shutdownErrors.first.error, isA<TimeoutException>());
      expect(stopwatch.elapsedMilliseconds, lessThan(400));
      expect(
        events,
        equals(<String>[
          'init:start:A',
          'init:done:A',
          'init:hanging',
          'init:start:C',
          'init:done:C',
          'shutdown:start:C',
          'shutdown:done:C',
          'shutdown:hanging:start',
        ]),
      );

      // Ensure late rejection from timed-out hook does not leak uncaught error.
      await Future<void>.delayed(const Duration(milliseconds: 180));
    });
  });

  group('Zest signal handling', () {
    test('triggers graceful shutdown on OS signal and cancels listeners',
        () async {
      final events = <String>[];
      final signalController = StreamController<ProcessSignal>();
      var cancelled = false;
      signalController.onCancel = () {
        cancelled = true;
      };

      final app = Zest(
        config: ZestConfig.empty(),
        signalStreams: <Stream<ProcessSignal>>[signalController.stream],
      )
        ..register(_RecordingHook('first', events))
        ..register(_RecordingHook('second', events));

      await app.boot();
      expect(app.isRunning, isTrue);

      signalController.add(ProcessSignal.sigint);
      await app.done;

      expect(app.state, equals(ZestLifecycleState.stopped));
      expect(cancelled, isTrue);
      expect(
        events,
        equals(<String>[
          'init:start:first',
          'init:done:first',
          'init:start:second',
          'init:done:second',
          'shutdown:start:second',
          'shutdown:done:second',
          'shutdown:start:first',
          'shutdown:done:first',
        ]),
      );

      await signalController.close();
    });

    test('attaches and cleans up real platform signal listeners cleanly',
        () async {
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: true,
      );

      await app.boot();
      expect(app.isRunning, isTrue);
      await app.shutdown();
      expect(app.state, equals(ZestLifecycleState.stopped));
    });
  });
}
