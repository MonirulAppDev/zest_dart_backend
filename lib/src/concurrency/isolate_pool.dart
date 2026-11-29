import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import '../core/lifecycle.dart';
import '../di/disposable.dart';

/// Thrown when an [IsolatePool] task exceeds its configured execution timeout.
class IsolateTaskTimeoutException extends TimeoutException {
  /// Creates an [IsolateTaskTimeoutException].
  IsolateTaskTimeoutException(Duration duration)
      : super('Isolate task exceeded timeout of ${duration.inMilliseconds}ms.',
            duration);
}

/// Thrown when submitting to or awaiting an [IsolatePool] that has been
/// disposed or shut down.
class IsolatePoolDisposedException implements Exception {
  /// Creates an [IsolatePoolDisposedException].
  const IsolatePoolDisposedException([
    this.message = 'IsolatePool has been disposed.',
  ]);

  /// Descriptive error message.
  final String message;

  @override
  String toString() => 'IsolatePoolDisposedException: $message';
}

/// Thrown when [IsolatePool.maxQueueSize] is reached and no additional tasks
/// can be queued.
class IsolatePoolQueueFullException implements Exception {
  /// Creates an [IsolatePoolQueueFullException].
  const IsolatePoolQueueFullException(this.maxQueueSize);

  /// Configured maximum queue capacity.
  final int maxQueueSize;

  @override
  String toString() =>
      'IsolatePoolQueueFullException: Queue capacity of $maxQueueSize reached.';
}

/// Signature for CPU-heavy isolate-sendable tasks executed in [IsolatePool].
typedef IsolateTask<P, R> = FutureOr<R> Function(P input);

/// Reusable pool of persistent worker [Isolate]s for offloading CPU-intensive
/// work off the main HTTP event loop.
///
/// Implements both [ZestLifecycle] and [AsyncDisposable] so registering an
/// [IsolatePool] in `Zest` automatically warms up workers on `boot()` and
/// terminates all worker isolates cleanly on `shutdown()`.
class IsolatePool implements ZestLifecycle, AsyncDisposable {
  /// Creates an [IsolatePool].
  ///
  /// [workerCount] defaults to `Platform.numberOfProcessors.clamp(2, 8)`.
  IsolatePool({
    int? workerCount,
    this.maxQueueSize,
    this.defaultTimeout,
  }) : workerCount = workerCount ?? Platform.numberOfProcessors.clamp(2, 8) {
    RangeError.checkValueInInterval(this.workerCount, 1, 256, 'workerCount');
    if (maxQueueSize != null) {
      RangeError.checkNotNegative(maxQueueSize!, 'maxQueueSize');
    }
  }

  /// Number of persistent worker isolates maintained by this pool.
  final int workerCount;

  /// Optional maximum number of queued tasks waiting for a free worker.
  final int? maxQueueSize;

  /// Default timeout applied to tasks when no per-call timeout is given.
  final Duration? defaultTimeout;

  final List<_Worker> _workers = <_Worker>[];
  final Queue<_QueuedTask> _queue = Queue<_QueuedTask>();
  final Map<int, _QueuedTask> _inFlight = <int, _QueuedTask>{};

  Future<void>? _initFuture;
  Future<void>? _disposeFuture;
  bool _initialized = false;
  bool _disposed = false;
  int _nextTaskId = 1;
  int _completedTasks = 0;
  int _failedTasks = 0;

  /// Whether worker isolates have been spawned and initialized.
  bool get isInitialized => _initialized;

  /// Whether this pool has been disposed.
  bool get isDisposed => _disposed;

  /// Number of workers currently executing a task.
  int get activeWorkers => _inFlight.length;

  /// Number of tasks waiting in the FIFO queue.
  int get queuedTasks => _queue.length;

  /// Total number of tasks completed successfully.
  int get completedTasks => _completedTasks;

  /// Total number of tasks that threw an error or timed out.
  int get failedTasks => _failedTasks;

  @override
  Future<void> onInit() => ensureInitialized();

  @override
  Future<void> onShutdown() => dispose();

  /// Pre-warms all [workerCount] worker isolates.
  Future<void> ensureInitialized() {
    if (_disposed) {
      throw const IsolatePoolDisposedException();
    }
    if (_initialized) {
      return Future<void>.value();
    }
    return _initFuture ??= _spawnInitialWorkers();
  }

  Future<void> _spawnInitialWorkers() async {
    try {
      final spawned = await Future.wait<_Worker>(
        List<Future<_Worker>>.generate(workerCount, (_) => _spawnWorker()),
      );
      if (_disposed) {
        for (final worker in spawned) {
          _terminateWorkerImmediate(worker);
        }
        return;
      }
      _workers.addAll(spawned);
      _initialized = true;
      _dispatchAvailable();
    } catch (error) {
      _initFuture = null;
      rethrow;
    }
  }

  /// Submits [task] with [payload] to run in an isolate worker.
  ///
  /// Both [task] (top-level or static function) and [payload] / return value
  /// must be sendable across Dart isolates. Enforces [timeout] (falling back
  /// to [defaultTimeout]) without poisoning the pool if a worker stalls.
  Future<R> run<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) {
    if (_disposed) {
      return Future<R>.error(const IsolatePoolDisposedException());
    }
    if (_initialized) {
      return _enqueueAndDispatch<P, R>(task, payload, timeout: timeout);
    }
    return _initAndRun<P, R>(task, payload, timeout: timeout);
  }

  Future<R> _initAndRun<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) async {
    await ensureInitialized();
    if (_disposed) {
      throw const IsolatePoolDisposedException();
    }
    return _enqueueAndDispatch<P, R>(task, payload, timeout: timeout);
  }

  Future<R> _enqueueAndDispatch<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) {
    final hasFreeWorker = _workers.any((_Worker w) => !w.busy && !w.retired);
    if (!hasFreeWorker &&
        maxQueueSize != null &&
        _queue.length >= maxQueueSize!) {
      return Future<R>.error(IsolatePoolQueueFullException(maxQueueSize!));
    }

    final completer = Completer<Object?>();
    final queued = _QueuedTask(
      id: _nextTaskId++,
      boundTask: _bindTask<P, R>(task, payload),
      completer: completer,
      timeout: timeout ?? defaultTimeout,
    );

    _queue.addLast(queued);
    _dispatchAvailable();

    return completer.future.then((Object? value) => value as R);
  }

  /// Alias for [run].
  Future<R> execute<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) =>
      run<P, R>(task, payload, timeout: timeout);

  /// Cancels queued tasks, waits up to [gracePeriod] for active tasks to
  /// finish (if any), and terminates all worker isolates cleanly.
  @override
  Future<void> dispose({Duration? gracePeriod}) {
    return _disposeFuture ??= _performDispose(gracePeriod: gracePeriod);
  }

  Future<void> _performDispose({Duration? gracePeriod}) async {
    _disposed = true;

    // Wait for any in-progress initial spawn to settle so no orphaned isolates
    // remain.
    final init = _initFuture;
    if (init != null && !_initialized) {
      try {
        await init;
      } catch (_) {}
    }

    // Reject all pending queued tasks immediately.
    while (_queue.isNotEmpty) {
      final pending = _queue.removeFirst();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(const IsolatePoolDisposedException());
      }
    }

    if (_inFlight.isNotEmpty) {
      final activeFutures = _inFlight.values
          .map(
            (_QueuedTask t) =>
                t.completer.future.catchError((Object _) => null),
          )
          .toList(growable: false);
      final waitAll = Future.wait<void>(activeFutures);
      if (gracePeriod != null) {
        try {
          await waitAll.timeout(gracePeriod);
        } on TimeoutException {
          // Force fail remaining in-flight tasks before killing workers.
        }
      } else {
        await waitAll;
      }
    }

    for (final task in _inFlight.values.toList(growable: false)) {
      task.timer?.cancel();
      if (!task.completer.isCompleted) {
        task.completer.completeError(const IsolatePoolDisposedException());
      }
    }
    _inFlight.clear();

    final workers = List<_Worker>.of(_workers);
    _workers.clear();
    for (final worker in workers) {
      _shutdownWorkerCleanly(worker);
    }
  }

  void _dispatchAvailable() {
    if (_disposed || _queue.isEmpty) {
      return;
    }

    for (final worker in _workers) {
      if (_queue.isEmpty) {
        break;
      }
      if (worker.busy || worker.retired) {
        continue;
      }

      final task = _queue.removeFirst();
      if (task.completer.isCompleted) {
        continue;
      }

      worker.busy = true;
      worker.activeTaskId = task.id;
      _inFlight[task.id] = task;

      final timeout = task.timeout;
      if (timeout != null) {
        task.timer =
            Timer(timeout, () => _handleTimeout(worker, task, timeout));
      }

      worker.commandPort.send(
        _WorkerCommand(
          taskId: task.id,
          boundTask: task.boundTask,
        ),
      );
    }
  }

  void _handleTimeout(_Worker worker, _QueuedTask task, Duration timeout) {
    final removed = _inFlight.remove(task.id);
    if (removed == null) {
      return;
    }

    worker.retired = true;
    _workers.remove(worker);
    _terminateWorkerImmediate(worker);
    _failedTasks++;

    if (!task.completer.isCompleted) {
      task.completer.completeError(IsolateTaskTimeoutException(timeout));
    }

    if (!_disposed) {
      unawaited(_spawnReplacementWorker());
    }
  }

  Future<void> _spawnReplacementWorker() async {
    try {
      final replacement = await _spawnWorker();
      if (_disposed) {
        _terminateWorkerImmediate(replacement);
        return;
      }
      _workers.add(replacement);
      _dispatchAvailable();
    } catch (_) {
      // Ignore replacement failures during concurrent disposal.
    }
  }

  Future<_Worker> _spawnWorker() async {
    final readyPort = ReceivePort();
    final replyPort = ReceivePort();
    final isolate = await Isolate.spawn<_WorkerBootstrap>(
      _workerEntryPoint,
      _WorkerBootstrap(
        readyPort: readyPort.sendPort,
        replyPort: replyPort.sendPort,
      ),
      errorsAreFatal: false,
    );

    final commandPort = await readyPort.first as SendPort;
    readyPort.close();

    final worker = _Worker(
      isolate: isolate,
      commandPort: commandPort,
      replyPort: replyPort,
    );

    worker.attachReplySubscription(
      replyPort.listen((Object? message) {
        _handleWorkerMessage(worker, message);
      }),
    );

    return worker;
  }

  void _handleWorkerMessage(_Worker worker, Object? message) {
    if (worker.retired) {
      return;
    }
    if (message is! _WorkerReply) {
      return;
    }

    final task = _inFlight.remove(message.taskId);
    if (task == null) {
      return;
    }
    task.timer?.cancel();
    worker.busy = false;
    worker.activeTaskId = null;

    if (message.isSuccess) {
      _completedTasks++;
      if (!task.completer.isCompleted) {
        task.completer.complete(message.result);
      }
    } else {
      _failedTasks++;
      if (!task.completer.isCompleted) {
        final stackTrace = message.stackTrace == null
            ? StackTrace.current
            : StackTrace.fromString(message.stackTrace!);
        task.completer.completeError(
          message.error ?? StateError('Isolate task failed.'),
          stackTrace,
        );
      }
    }

    _dispatchAvailable();
  }

  void _shutdownWorkerCleanly(_Worker worker) {
    worker.closePort();
    try {
      worker.commandPort.send(null);
    } catch (_) {
      worker.isolate.kill(priority: Isolate.immediate);
    }
  }

  void _terminateWorkerImmediate(_Worker worker) {
    worker.closePort();
    worker.isolate.kill(priority: Isolate.immediate);
  }
}

Future<Object?> Function() _bindTask<P, R>(
  IsolateTask<P, R> task,
  P payload,
) {
  return () {
    final completer = Completer<Object?>();
    Future<R>.sync(() => task(payload)).then(
      (R value) => completer.complete(value as Object?),
      onError: completer.completeError,
    );
    return completer.future;
  };
}

void _workerEntryPoint(_WorkerBootstrap bootstrap) {
  final commandPort = ReceivePort();
  bootstrap.readyPort.send(commandPort.sendPort);

  commandPort.listen((Object? message) async {
    if (message == null) {
      commandPort.close();
      return;
    }
    if (message is! _WorkerCommand) {
      return;
    }

    try {
      final result = await message.boundTask();
      try {
        bootstrap.replyPort.send(
          _WorkerReply.success(message.taskId, result),
        );
      } catch (sendError, sendSt) {
        bootstrap.replyPort.send(
          _WorkerReply.failure(
            message.taskId,
            'Isolate result could not be sent across isolate boundary: $sendError',
            '$sendSt',
          ),
        );
      }
    } catch (error, stackTrace) {
      try {
        bootstrap.replyPort.send(
          _WorkerReply.failure(message.taskId, error, '$stackTrace'),
        );
      } catch (_) {
        bootstrap.replyPort.send(
          _WorkerReply.failure(message.taskId, '$error', '$stackTrace'),
        );
      }
    }
  });
}

final class _WorkerBootstrap {
  const _WorkerBootstrap({
    required this.readyPort,
    required this.replyPort,
  });

  final SendPort readyPort;
  final SendPort replyPort;
}

final class _WorkerCommand {
  const _WorkerCommand({
    required this.taskId,
    required this.boundTask,
  });

  final int taskId;
  final Future<Object?> Function() boundTask;
}

final class _WorkerReply {
  const _WorkerReply.success(this.taskId, this.result)
      : isSuccess = true,
        error = null,
        stackTrace = null;

  const _WorkerReply.failure(this.taskId, this.error, this.stackTrace)
      : isSuccess = false,
        result = null;

  final int taskId;
  final bool isSuccess;
  final Object? result;
  final Object? error;
  final String? stackTrace;
}

final class _Worker {
  _Worker({
    required this.isolate,
    required this.commandPort,
    required this.replyPort,
  });

  final Isolate isolate;
  final SendPort commandPort;
  final ReceivePort replyPort;
  StreamSubscription<Object?>? _replySubscription;
  int? activeTaskId;
  bool busy = false;
  bool retired = false;

  void attachReplySubscription(StreamSubscription<Object?> subscription) {
    _replySubscription = subscription;
  }

  void closePort() {
    retired = true;
    unawaited(_replySubscription?.cancel());
    _replySubscription = null;
    replyPort.close();
  }
}

final class _QueuedTask {
  _QueuedTask({
    required this.id,
    required this.boundTask,
    required this.completer,
    required this.timeout,
  });

  final int id;
  final Future<Object?> Function() boundTask;
  final Completer<Object?> completer;
  final Duration? timeout;
  Timer? timer;
}
