import 'dart:async';
import 'dart:math';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _EmailPayload {
  const _EmailPayload(this.to, this.subject);

  factory _EmailPayload.fromJson(Map<String, dynamic> json) => _EmailPayload(
        json['to'] as String,
        json['subject'] as String,
      );

  final String to;
  final String subject;
}

class _WelcomeEmailJob extends ZestJob<Map<String, dynamic>> {
  const _WelcomeEmailJob(this.to);

  final String to;

  @override
  String get jobType => 'email.welcome';

  @override
  Map<String, dynamic> get payload => <String, dynamic>{
        'to': to,
        'subject': 'Welcome!',
      };

  @override
  int get priority => 5;
}

class _JobResourceTracker implements AsyncDisposable {
  _JobResourceTracker(this.events);

  final List<String> events;

  @override
  Future<void> dispose() async {
    events.add('scope:disposed');
  }
}

void main() {
  group('InMemoryJobQueue, DLQ & JobWorker', () {
    test(
        'processes ready jobs by descending priority, respects delay, and propagates ZestContext + ZestScope',
        () async {
      var now = DateTime.utc(2026, 11, 30, 12, 0, 0);
      final executed = <String>[];
      final scopeEvents = <String>[];

      final container = ZestContainer()
        ..registerScoped<_JobResourceTracker>(
          (ZestScope _) => _JobResourceTracker(scopeEvents),
        );
      addTearDown(container.dispose);

      final queue = InMemoryJobQueue(
        container: container,
        clock: () => now,
      );
      addTearDown(queue.dispose);

      queue.registerHandler<Map<String, dynamic>>(
        'task',
        (Map<String, dynamic> payload, JobContext ctx) async {
          ctx.scope!.get<_JobResourceTracker>();
          executed.add(
            '${payload['name']}|req=${ZestContext.requestId}|'
            'tenant=${ZestContext.tenantId}|job=${ctx.jobId}',
          );
        },
      );

      queue.registerHandler<_EmailPayload>(
        'email.welcome',
        (_EmailPayload payload, JobContext ctx) async {
          executed.add('email:${payload.to}:${payload.subject}');
        },
        decode: _EmailPayload.fromJson,
      );

      final ctxData = ZestContextData(
        requestId: 'http-req-77',
        tenantId: 'tenant-zest',
      );
      await ZestContext.runWith<void>(ctxData, () async {
        await queue.enqueue<Map<String, dynamic>>(
          'task',
          const <String, dynamic>{'name': 'low'},
          priority: 1,
        );
        await queue.enqueue<Map<String, dynamic>>(
          'task',
          const <String, dynamic>{'name': 'high-first'},
          priority: 10,
        );
        await queue.enqueue<Map<String, dynamic>>(
          'task',
          const <String, dynamic>{'name': 'high-second'},
          priority: 10,
        );
        await queue.dispatchAfter<Map<String, dynamic>>(
          'task',
          const <String, dynamic>{'name': 'delayed'},
          const Duration(seconds: 30),
          priority: 100,
        );
      });

      await queue.dispatch(const _WelcomeEmailJob('alice@zest.dev'));

      // Ready jobs run immediately; delayed job stays untouched until clock advances.
      final processedNow = await queue.processReadyJobs();
      expect(processedNow, 4);
      expect(queue.pendingCount, 1);
      expect(executed[0],
          startsWith('high-first|req=http-req-77|tenant=tenant-zest'));
      expect(executed[1],
          startsWith('high-second|req=http-req-77|tenant=tenant-zest'));
      expect(executed[2], 'email:alice@zest.dev:Welcome!');
      expect(executed[3], startsWith('low|req=http-req-77|tenant=tenant-zest'));
      expect(scopeEvents,
          hasLength(3)); // 3 'task' jobs created+disposed scoped tracker.

      // Advance simulated clock by 30 seconds -> delayed job runs.
      now = now.add(const Duration(seconds: 30));
      expect(await queue.processReadyJobs(), 1);
      expect(queue.pendingCount, 0);
      expect(executed.last,
          startsWith('delayed|req=http-req-77|tenant=tenant-zest'));
    });

    test(
        'retries with backoff up to maxAttempts, dead-letters failures, and requeues DLQ entries',
        () async {
      var now = DateTime.utc(2026, 11, 30, 14, 0, 0);
      final deadLettered = <DeadLetterEntry>[];
      var shouldFail = true;
      var runCount = 0;

      final queue = InMemoryJobQueue(
        clock: () => now,
        retryPolicy: RetryPolicy(
          initialDelay: const Duration(seconds: 10),
          maxDelay: const Duration(minutes: 5),
          backoffStrategy: BackoffStrategy.exponential,
        ),
        onDeadLetter: deadLettered.add,
      );
      addTearDown(queue.dispose);

      queue.registerHandler<String>('webhook',
          (String url, JobContext ctx) async {
        runCount++;
        if (shouldFail) {
          throw StateError('502 downstream unavailable');
        }
      });

      final job = await queue.enqueue<String>(
        'webhook',
        'https://hooks.example.test/1',
        maxAttempts: 3,
      );

      // Attempt 1 fails -> backoff = 10s, status retrying.
      expect(await queue.processReadyJobs(), 1);
      var snapshot = await queue.getJob(job.id);
      expect(snapshot!.status, JobStatus.retrying);
      expect(snapshot.attempts, 1);

      // Too early at +5s.
      now = now.add(const Duration(seconds: 5));
      expect(await queue.processReadyJobs(), 0);

      // At +10s attempt 2 executes and fails -> backoff = 20s.
      now = now.add(const Duration(seconds: 5));
      expect(await queue.processReadyJobs(), 1);
      snapshot = await queue.getJob(job.id);
      expect(snapshot!.attempts, 2);
      expect(snapshot.status, JobStatus.retrying);

      // At +20s attempt 3 executes and fails -> moved to DLQ!
      now = now.add(const Duration(seconds: 20));
      expect(await queue.processReadyJobs(), 1);

      snapshot = await queue.getJob(job.id);
      expect(snapshot!.status, JobStatus.deadLettered);
      expect(snapshot.attempts, 3);
      expect(runCount, 3);

      final dlq = await queue.listDeadLetterJobs();
      expect(dlq, hasLength(1));
      expect(deadLettered, hasLength(1));
      expect(dlq.single.jobId, job.id);
      expect(dlq.single.jobType, 'webhook');
      expect(dlq.single.payload, 'https://hooks.example.test/1');
      expect(dlq.single.attempts, 3);
      expect(dlq.single.failureReason, contains('502 downstream unavailable'));

      // Requeue from DLQ after downstream recovers -> executes successfully!
      shouldFail = false;
      final requeued = await queue.requeueDeadLetterJob(job.id);
      expect(requeued.attempts, 0);
      expect(requeued.status, JobStatus.pending);
      expect(requeued.lastError, isNull);
      expect(await queue.listDeadLetterJobs(), isEmpty);

      expect(await queue.processReadyJobs(), 1);
      final completed = await queue.getJob(job.id);
      expect(completed!.status, JobStatus.completed);
      expect(runCount, 4);

      // Enqueue another failing job to test purgeDeadLetterJob.
      shouldFail = true;
      final bad = await queue.enqueue<String>('webhook', 'bad', maxAttempts: 1);
      await queue.processReadyJobs();
      expect(queue.deadLetterCount, 1);
      expect(await queue.purgeDeadLetterJob(bad.id), isTrue);
      expect(await queue.purgeDeadLetterJob(bad.id), isFalse);
      expect(queue.deadLetterCount, 0);
    });

    test(
        'startWorkers respects bounded concurrency and JobWorker drains gracefully on shutdown',
        () async {
      final queue = InMemoryJobQueue();
      final worker = JobWorker(
        queue: queue,
        concurrency: 2,
        pollInterval: const Duration(milliseconds: 10),
      );

      var inFlight = 0;
      var maxObservedConcurrency = 0;
      var completedJobs = 0;
      final firstTwoStarted = Completer<void>();
      final releaseGate = Completer<void>();

      queue.registerHandler<int>('work', (int idx, JobContext ctx) async {
        inFlight++;
        maxObservedConcurrency = max(maxObservedConcurrency, inFlight);
        if (inFlight == 2 && !firstTwoStarted.isCompleted) {
          firstTwoStarted.complete();
        }
        await releaseGate.future;
        inFlight--;
        completedJobs++;
      });

      await worker.onInit();
      for (var i = 0; i < 4; i++) {
        await queue.enqueue<int>('work', i);
      }

      await firstTwoStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(maxObservedConcurrency, 2);
      expect(queue.activeWorkerCount, 2);

      // Start shutdown while 2 jobs are still running; release gate and verify clean drain.
      final shutdownFuture = worker.onShutdown();
      releaseGate.complete();
      await shutdownFuture;

      expect(queue.activeWorkerCount, 0);
      expect(completedJobs, 2);
    });
  });
}
