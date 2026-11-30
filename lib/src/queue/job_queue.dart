import 'dart:async';

import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/lifecycle.dart';
import '../di/container.dart';
import '../di/disposable.dart';
import '../resilience/retry_policy.dart';
import '../security/security_toolkit.dart';

/// Lifecycle states for background jobs inside [JobQueue].
enum JobStatus {
  /// Queued and waiting for its [JobEnvelope.availableAt] timestamp or worker slot.
  pending,

  /// Scheduled cleanly in the future (`delay > Duration.zero`).
  delayed,

  /// Currently executing inside a worker.
  running,

  /// Finished successfully.
  completed,

  /// Failed at least once and re-scheduled with backoff for another attempt.
  retrying,

  /// Exhausted `maxAttempts` and moved into the Dead-Letter Queue (DLQ).
  deadLettered,

  /// Cancelled or purged before completion.
  cancelled,
}

/// Optional strongly-typed job object encapsulating job type, payload, and
/// scheduling parameters.
abstract class ZestJob<P extends Object> {
  /// Creates a [ZestJob].
  const ZestJob();

  /// Unique job type identifier matching a registered handler.
  String get jobType;

  /// Typed job payload delivered to the registered handler.
  P get payload;

  /// Execution priority (higher values execute before lower values).
  int get priority => 0;

  /// Initial delay before first execution attempt.
  Duration get delay => Duration.zero;

  /// Maximum execution attempts before transitioning to the DLQ.
  int get maxAttempts => 3;
}

/// Captured ambient [ZestContext] metadata serialized with a queued job so
/// background execution preserves correlation, request, tenant, and user IDs.
@immutable
class JobContextSnapshot {
  /// Creates a [JobContextSnapshot].
  const JobContextSnapshot({
    this.requestId,
    this.correlationId,
    this.tenantId,
    this.userId,
    this.values = const <String, Object?>{},
  });

  /// Captures the active [ZestContext.current] snapshot, or returns `null` when
  /// enqueued outside an active request/context zone.
  static JobContextSnapshot? captureCurrent() {
    final current = ZestContext.current;
    if (current == null) {
      return null;
    }
    return JobContextSnapshot(
      requestId: current.requestId,
      correlationId: current.correlationId,
      tenantId: current.tenantId,
      userId: current.userId,
      values: Map<String, Object?>.unmodifiable(current.values),
    );
  }

  /// Originating HTTP/execution request ID, if any.
  final String? requestId;

  /// Distributed correlation ID, if any.
  final String? correlationId;

  /// Originating multi-tenant ID, if any.
  final String? tenantId;

  /// Originating authenticated user ID, if any.
  final String? userId;

  /// Shallow copy of ambient custom context values at enqueue time.
  final Map<String, Object?> values;
}

/// Immutable queue item envelope tracking scheduling, attempts, and status.
@immutable
class JobEnvelope {
  /// Creates a [JobEnvelope].
  const JobEnvelope({
    required this.id,
    required this.jobType,
    required this.payload,
    this.priority = 0,
    required this.availableAt,
    required this.createdAt,
    this.attempts = 0,
    this.maxAttempts = 3,
    this.lastError,
    this.status = JobStatus.pending,
    this.contextSnapshot,
  });

  /// Unique job identifier.
  final String id;

  /// Registered job handler key.
  final String jobType;

  /// Typed payload object or JSON-serializable map.
  final Object payload;

  /// Scheduling priority (higher numbers execute sooner).
  final int priority;

  /// UTC timestamp at or after which a worker may run this job.
  final DateTime availableAt;

  /// UTC timestamp when the job was first enqueued.
  final DateTime createdAt;

  /// Total execution attempts started so far.
  final int attempts;

  /// Maximum execution attempts permitted before moving to DLQ.
  final int maxAttempts;

  /// Error message captured from the most recent failed attempt, if any.
  final String? lastError;

  /// Current [JobStatus].
  final JobStatus status;

  /// Captured ambient [ZestContext] metadata from enqueue time, if any.
  final JobContextSnapshot? contextSnapshot;

  /// Returns a derived copy of this envelope with updated fields.
  JobEnvelope copyWith({
    DateTime? availableAt,
    int? attempts,
    String? lastError,
    bool clearLastError = false,
    JobStatus? status,
  }) {
    return JobEnvelope(
      id: id,
      jobType: jobType,
      payload: payload,
      priority: priority,
      availableAt: availableAt ?? this.availableAt,
      createdAt: createdAt,
      attempts: attempts ?? this.attempts,
      maxAttempts: maxAttempts,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      status: status ?? this.status,
      contextSnapshot: contextSnapshot,
    );
  }
}

/// Record stored in the Dead-Letter Queue once a job exhausts `maxAttempts`.
@immutable
class DeadLetterEntry {
  /// Creates a [DeadLetterEntry].
  const DeadLetterEntry({
    required this.jobId,
    required this.jobType,
    required this.payload,
    required this.failureReason,
    this.stackTrace,
    required this.failedAt,
    required this.attempts,
    required this.envelope,
  });

  /// Unique job identifier matching [envelope.id].
  final String jobId;

  /// Job type key.
  final String jobType;

  /// Job payload preserved for inspection or requeue.
  final Object payload;

  /// Diagnostic message from the final failed execution attempt.
  final String failureReason;

  /// Optional captured stack trace text from the final failure.
  final String? stackTrace;

  /// UTC timestamp when the job was dead-lettered.
  final DateTime failedAt;

  /// Number of attempts executed before dead-lettering.
  final int attempts;

  /// Full original [JobEnvelope] snapshot used by `requeueDeadLetterJob`.
  final JobEnvelope envelope;
}

/// Execution context passed to registered [JobQueue] handlers.
class JobContext {
  /// Creates a [JobContext].
  const JobContext({
    required this.envelope,
    required this.attempt,
    required this.startedAt,
    this.container,
    this.scope,
  });

  /// Current [JobEnvelope].
  final JobEnvelope envelope;

  /// 1-based execution attempt number (`1`, `2`, ...).
  final int attempt;

  /// UTC timestamp when this attempt began executing.
  final DateTime startedAt;

  /// Optional root DI container bound to the queue.
  final ZestContainer? container;

  /// Isolated per-job [ZestScope] automatically disposed after execution, if
  /// [container] is configured.
  final ZestScope? scope;

  /// Convenience shortcut for `envelope.id`.
  String get jobId => envelope.id;

  /// Convenience shortcut for `envelope.jobType`.
  String get jobType => envelope.jobType;
}

/// Background job queue contract with handler registration, delayed/priority
/// scheduling, worker concurrency, retry backoff, and Dead-Letter Queue APIs.
abstract class JobQueue implements ZestLifecycle, AsyncDisposable {
  /// Creates a base [JobQueue].
  const JobQueue();

  /// Registers a typed [handler] for [jobType] (with optional JSON [decode]
  /// converter when payloads are stored as `Map<String, dynamic>`).
  void registerHandler<P extends Object>(
    String jobType,
    Future<void> Function(P payload, JobContext ctx) handler, {
    P Function(Map<String, dynamic>)? decode,
  });

  /// Enqueues [payload] under [jobType] with optional [priority], [delay],
  /// and [maxAttempts].
  Future<JobEnvelope> enqueue<P extends Object>(
    String jobType,
    P payload, {
    int priority = 0,
    Duration delay = Duration.zero,
    int maxAttempts = 3,
  });

  /// Convenience alias for scheduling [payload] after [delay].
  Future<JobEnvelope> dispatchAfter<P extends Object>(
    String jobType,
    P payload,
    Duration delay, {
    int priority = 0,
    int maxAttempts = 3,
  }) {
    return enqueue<P>(
      jobType,
      payload,
      priority: priority,
      delay: delay,
      maxAttempts: maxAttempts,
    );
  }

  /// Dispatches a strongly-typed [ZestJob] instance.
  Future<JobEnvelope> dispatch<P extends Object>(ZestJob<P> job) {
    return enqueue<P>(
      job.jobType,
      job.payload,
      priority: job.priority,
      delay: job.delay,
      maxAttempts: job.maxAttempts,
    );
  }

  /// Starts background worker polling with bounded [concurrency] and
  /// [pollInterval].
  Future<void> startWorkers({
    int concurrency = 2,
    Duration pollInterval = const Duration(milliseconds: 50),
  });

  /// Stops accepting new jobs from the queue and awaits in-flight jobs up to
  /// [timeout].
  Future<void> stopWorkers({Duration timeout = const Duration(seconds: 10)});

  /// Synchronously triggers execution of ready jobs (up to [maxJobs]) and waits
  /// for them to finish — ideal for deterministic unit tests and manual draining.
  Future<int> processReadyJobs({int maxJobs = 100});

  /// Fetches the current [JobEnvelope] snapshot for [jobId], or `null` if not
  /// found.
  Future<JobEnvelope?> getJob(String jobId);

  /// Lists all [DeadLetterEntry] records currently in the Dead-Letter Queue.
  Future<List<DeadLetterEntry>> listDeadLetterJobs();

  /// Moves a dead-lettered job back into the active queue with reset attempt
  /// count and optional [delay].
  Future<JobEnvelope> requeueDeadLetterJob(
    String jobId, {
    Duration delay = Duration.zero,
  });

  /// Permanently removes [jobId] from the Dead-Letter Queue (`true` if found).
  Future<bool> purgeDeadLetterJob(String jobId);
}

/// Optional standalone [ZestLifecycle] wrapper coordinating worker startup and
/// graceful shutdown for any [JobQueue].
class JobWorker implements ZestLifecycle, AsyncDisposable {
  /// Creates a [JobWorker] managing [queue].
  JobWorker({
    required this.queue,
    this.concurrency = 2,
    this.pollInterval = const Duration(milliseconds: 50),
    this.shutdownTimeout = const Duration(seconds: 10),
  });

  /// Target job queue driven by this worker.
  final JobQueue queue;

  /// Maximum concurrent jobs executed simultaneously.
  final int concurrency;

  /// Polling interval for delayed/queued work.
  final Duration pollInterval;

  /// Maximum duration waited for in-flight jobs during shutdown.
  final Duration shutdownTimeout;

  @override
  Future<void> onInit() => queue.startWorkers(
        concurrency: concurrency,
        pollInterval: pollInterval,
      );

  @override
  Future<void> onShutdown() => queue.stopWorkers(timeout: shutdownTimeout);

  @override
  Future<void> dispose() => onShutdown();
}

final class _RegisteredJobHandler {
  const _RegisteredJobHandler({
    required this.invoke,
  });

  final Future<void> Function(Object payload, JobContext ctx) invoke;
}

final class _QueuedItem {
  _QueuedItem(this.envelope, this.sequence);

  JobEnvelope envelope;
  final int sequence;
}

/// High-speed AOT-safe in-memory [JobQueue] supporting priorities, delayed jobs,
/// exponential retry backoff via [RetryPolicy], bounded concurrency workers,
/// [ZestContext] propagation, and a full Dead-Letter Queue (DLQ).
class InMemoryJobQueue extends JobQueue {
  /// Creates an [InMemoryJobQueue].
  InMemoryJobQueue({
    this.container,
    RetryPolicy? retryPolicy,
    DateTime Function()? clock,
    this.onDeadLetter,
    this.onJobError,
  })  : retryPolicy = retryPolicy ??
            RetryPolicy(
              initialDelay: const Duration(milliseconds: 50),
              maxDelay: const Duration(seconds: 30),
              backoffStrategy: BackoffStrategy.exponential,
            ),
        _clock = clock ?? DateTime.now;

  /// Optional root [ZestContainer] used to spawn isolated per-job [ZestScope]s.
  final ZestContainer? container;

  /// Retry backoff configuration applied when a job fails below `maxAttempts`.
  final RetryPolicy retryPolicy;

  /// Optional observer invoked whenever a job enters the Dead-Letter Queue.
  final void Function(DeadLetterEntry entry)? onDeadLetter;

  /// Optional observer invoked on every failed attempt.
  final void Function(JobEnvelope job, Object error, StackTrace stackTrace)?
      onJobError;

  final DateTime Function() _clock;
  final Map<String, _RegisteredJobHandler> _handlers =
      <String, _RegisteredJobHandler>{};
  final Map<String, _QueuedItem> _activeItems = <String, _QueuedItem>{};
  final Map<String, JobEnvelope> _allJobs = <String, JobEnvelope>{};
  final Map<String, DeadLetterEntry> _deadLetter = <String, DeadLetterEntry>{};

  final Set<Future<void>> _inFlightExecutions = <Future<void>>{};
  Timer? _pollTimer;
  bool _workersRunning = false;
  bool _stopping = false;
  int _concurrency = 2;
  int _sequence = 0;

  /// Number of pending, delayed, or retrying jobs remaining in the active queue.
  int get pendingCount => _activeItems.length;

  /// Number of jobs currently executing inside workers.
  int get activeWorkerCount => _inFlightExecutions.length;

  /// Number of entries currently stored in the Dead-Letter Queue.
  int get deadLetterCount => _deadLetter.length;

  DateTime _nowUtc() => _clock().toUtc();

  @override
  void registerHandler<P extends Object>(
    String jobType,
    Future<void> Function(P payload, JobContext ctx) handler, {
    P Function(Map<String, dynamic>)? decode,
  }) {
    final normalized = jobType.trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(jobType, 'jobType', 'jobType cannot be empty.');
    }
    _handlers[normalized] = _RegisteredJobHandler(
      invoke: (Object rawPayload, JobContext ctx) {
        final P typed;
        if (rawPayload is P) {
          typed = rawPayload;
        } else if (rawPayload is Map<String, dynamic> && decode != null) {
          typed = decode(rawPayload);
        } else {
          throw StateError(
            'Job "$normalized" payload has type ${rawPayload.runtimeType}, '
            'expected $P${decode == null ? ' (or provide decode)' : ''}.',
          );
        }
        return handler(typed, ctx);
      },
    );
  }

  @override
  Future<JobEnvelope> enqueue<P extends Object>(
    String jobType,
    P payload, {
    int priority = 0,
    Duration delay = Duration.zero,
    int maxAttempts = 3,
  }) async {
    final normalizedType = jobType.trim();
    if (normalizedType.isEmpty) {
      throw ArgumentError.value(jobType, 'jobType', 'jobType cannot be empty.');
    }
    if (delay.isNegative) {
      throw ArgumentError.value(delay, 'delay', 'delay cannot be negative.');
    }
    if (maxAttempts < 1) {
      throw ArgumentError.value(
        maxAttempts,
        'maxAttempts',
        'maxAttempts must be at least 1.',
      );
    }

    final now = _nowUtc();
    final availableAt = now.add(delay);
    final envelope = JobEnvelope(
      id: SecurityUtils.generateSecureToken(byteLength: 12, urlSafe: false),
      jobType: normalizedType,
      payload: payload,
      priority: priority,
      availableAt: availableAt,
      createdAt: now,
      maxAttempts: maxAttempts,
      status: delay > Duration.zero ? JobStatus.delayed : JobStatus.pending,
      contextSnapshot: JobContextSnapshot.captureCurrent(),
    );

    _insertActive(envelope);

    if (_workersRunning && !_stopping && delay == Duration.zero) {
      scheduleMicrotask(_pumpWorkers);
    }
    return envelope;
  }

  @override
  Future<void> startWorkers({
    int concurrency = 2,
    Duration pollInterval = const Duration(milliseconds: 50),
  }) async {
    if (concurrency < 1) {
      throw ArgumentError.value(
        concurrency,
        'concurrency',
        'concurrency must be >= 1.',
      );
    }
    if (pollInterval <= Duration.zero) {
      throw ArgumentError.value(
        pollInterval,
        'pollInterval',
        'pollInterval must be positive.',
      );
    }

    _pollTimer?.cancel();
    _concurrency = concurrency;
    _stopping = false;
    _workersRunning = true;

    _pollTimer = Timer.periodic(pollInterval, (_) => _pumpWorkers());
    scheduleMicrotask(_pumpWorkers);
  }

  @override
  Future<void> stopWorkers({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _stopping = true;
    _workersRunning = false;
    _pollTimer?.cancel();
    _pollTimer = null;

    if (_inFlightExecutions.isNotEmpty) {
      final pending = List<Future<void>>.of(_inFlightExecutions);
      try {
        await Future.wait<void>(pending).timeout(timeout);
      } on TimeoutException {
        // Bounded shutdown timeout reached; caller may still exit cleanly.
      }
    }
  }

  @override
  Future<int> processReadyJobs({int maxJobs = 100}) async {
    if (maxJobs < 1) {
      throw ArgumentError.value(maxJobs, 'maxJobs', 'maxJobs must be >= 1.');
    }

    var processed = 0;
    while (processed < maxJobs && !_stopping) {
      final nextItem = _dequeueNextReady();
      if (nextItem == null) {
        break;
      }
      processed++;
      await _runSingleJob(nextItem);
    }
    return processed;
  }

  @override
  Future<JobEnvelope?> getJob(String jobId) async => _allJobs[jobId];

  @override
  Future<List<DeadLetterEntry>> listDeadLetterJobs() async =>
      List<DeadLetterEntry>.unmodifiable(_deadLetter.values);

  @override
  Future<JobEnvelope> requeueDeadLetterJob(
    String jobId, {
    Duration delay = Duration.zero,
  }) async {
    final entry = _deadLetter.remove(jobId);
    if (entry == null) {
      throw StateError('No DeadLetterEntry found for job "$jobId".');
    }

    final now = _nowUtc();
    final resetEnvelope = entry.envelope.copyWith(
      attempts: 0,
      clearLastError: true,
      availableAt: now.add(delay),
      status: delay > Duration.zero ? JobStatus.delayed : JobStatus.pending,
    );
    _insertActive(resetEnvelope);

    if (_workersRunning && !_stopping && delay == Duration.zero) {
      scheduleMicrotask(_pumpWorkers);
    }
    return resetEnvelope;
  }

  @override
  Future<bool> purgeDeadLetterJob(String jobId) async =>
      _deadLetter.remove(jobId) != null;

  @override
  Future<void> onInit() => startWorkers();

  @override
  Future<void> onShutdown() => stopWorkers();

  @override
  Future<void> dispose() => stopWorkers();

  void _insertActive(JobEnvelope envelope) {
    _allJobs[envelope.id] = envelope;
    _activeItems[envelope.id] = _QueuedItem(envelope, _sequence++);
  }

  void _pumpWorkers() {
    if (!_workersRunning || _stopping) {
      return;
    }

    while (_workersRunning &&
        !_stopping &&
        _inFlightExecutions.length < _concurrency) {
      final item = _dequeueNextReady();
      if (item == null) {
        break;
      }
      late final Future<void> executionFuture;
      executionFuture = _runSingleJob(item).whenComplete(() {
        _inFlightExecutions.remove(executionFuture);
        if (_workersRunning && !_stopping) {
          scheduleMicrotask(_pumpWorkers);
        }
      });
      _inFlightExecutions.add(executionFuture);
    }
  }

  _QueuedItem? _dequeueNextReady() {
    final now = _nowUtc();
    _QueuedItem? best;
    for (final candidate in _activeItems.values) {
      if (candidate.envelope.availableAt.isAfter(now)) {
        continue;
      }
      if (best == null || _compareQueuePriority(candidate, best) < 0) {
        best = candidate;
      }
    }
    if (best != null) {
      _activeItems.remove(best.envelope.id);
    }
    return best;
  }

  static int _compareQueuePriority(_QueuedItem a, _QueuedItem b) {
    final priorityCmp = b.envelope.priority.compareTo(a.envelope.priority);
    if (priorityCmp != 0) {
      return priorityCmp;
    }
    final availableCmp =
        a.envelope.availableAt.compareTo(b.envelope.availableAt);
    if (availableCmp != 0) {
      return availableCmp;
    }
    return a.sequence.compareTo(b.sequence);
  }

  Future<void> _runSingleJob(_QueuedItem item) async {
    final attempt = item.envelope.attempts + 1;
    var currentEnvelope = item.envelope.copyWith(
      attempts: attempt,
      status: JobStatus.running,
    );
    _allJobs[currentEnvelope.id] = currentEnvelope;

    final startedAt = _nowUtc();
    final scope = container?.createScope();
    final snapshot = currentEnvelope.contextSnapshot;
    final zoneData = ZestContextData(
      requestId: snapshot?.requestId ?? currentEnvelope.id,
      correlationId: snapshot?.correlationId ?? currentEnvelope.id,
      tenantId: snapshot?.tenantId,
      userId: snapshot?.userId,
      scope: scope,
      values: <String, Object?>{
        ...?snapshot?.values,
        'jobId': currentEnvelope.id,
        'jobType': currentEnvelope.jobType,
        'jobAttempt': attempt,
      },
    );

    final jobContext = JobContext(
      envelope: currentEnvelope,
      attempt: attempt,
      startedAt: startedAt,
      container: container,
      scope: scope,
    );

    try {
      await ZestContext.runWith<void>(zoneData, () async {
        final handler = _handlers[currentEnvelope.jobType];
        if (handler == null) {
          throw StateError(
            'No handler registered for jobType "${currentEnvelope.jobType}".',
          );
        }
        await handler.invoke(currentEnvelope.payload, jobContext);
      });

      currentEnvelope = currentEnvelope.copyWith(
        clearLastError: true,
        status: JobStatus.completed,
      );
      _allJobs[currentEnvelope.id] = currentEnvelope;
    } catch (error, stackTrace) {
      onJobError?.call(currentEnvelope, error, stackTrace);
      final failedAt = _nowUtc();

      if (attempt < currentEnvelope.maxAttempts) {
        final backoff = retryPolicy.computeDelay(attempt);
        final retryEnvelope = currentEnvelope.copyWith(
          availableAt: failedAt.add(backoff),
          lastError: '$error',
          status: JobStatus.retrying,
        );
        _insertActive(retryEnvelope);
      } else {
        final deadEnvelope = currentEnvelope.copyWith(
          lastError: '$error',
          status: JobStatus.deadLettered,
        );
        _allJobs[deadEnvelope.id] = deadEnvelope;
        final deadEntry = DeadLetterEntry(
          jobId: deadEnvelope.id,
          jobType: deadEnvelope.jobType,
          payload: deadEnvelope.payload,
          failureReason: '$error',
          stackTrace: '$stackTrace',
          failedAt: failedAt,
          attempts: attempt,
          envelope: deadEnvelope,
        );
        _deadLetter[deadEntry.jobId] = deadEntry;
        onDeadLetter?.call(deadEntry);
      }
    } finally {
      if (scope != null) {
        await scope.disposeScope();
      }
    }
  }
}
