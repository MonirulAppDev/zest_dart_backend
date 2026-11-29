import 'dart:async';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('CronSchedule parsing and matching', () {
    test('parses wildcards, steps, ranges, lists, aliases, and presets', () {
      final everyFive = CronSchedule.parse('*/5 * * * *');
      expect(everyFive.matches(DateTime.utc(2026, 6, 1, 10, 0)), isTrue);
      expect(everyFive.matches(DateTime.utc(2026, 6, 1, 10, 15)), isTrue);
      expect(everyFive.matches(DateTime.utc(2026, 6, 1, 10, 17)), isFalse);

      // Weekday range 1-5 (Mon-Fri) at 09:00.
      final weekdayMorning = CronSchedule.parse('0 9 * * 1-5');
      // 2026-06-01 is Monday.
      expect(weekdayMorning.matches(DateTime.utc(2026, 6, 1, 9, 0)), isTrue);
      // 2026-06-05 is Friday.
      expect(weekdayMorning.matches(DateTime.utc(2026, 6, 5, 9, 0)), isTrue);
      // 2026-06-06 is Saturday.
      expect(weekdayMorning.matches(DateTime.utc(2026, 6, 6, 9, 0)), isFalse);
      // Wrong hour.
      expect(weekdayMorning.matches(DateTime.utc(2026, 6, 1, 10, 0)), isFalse);

      // List + stepped range + Sunday alias/7.
      final custom = CronSchedule.parse('10-50/20 8,12 * jan 0,3,7');
      expect(custom.minutes, equals(<int>{10, 30, 50}));
      expect(custom.hours, equals(<int>{8, 12}));
      expect(custom.months, equals(<int>{1}));
      expect(custom.daysOfWeek, equals(<int>{0, 3}));

      final hourly = CronSchedule.parse('@hourly');
      expect(hourly.matches(DateTime.utc(2026, 6, 1, 14, 0)), isTrue);
      expect(hourly.matches(DateTime.utc(2026, 6, 1, 14, 1)), isFalse);

      final daily = CronSchedule.parse('@daily');
      expect(daily.matches(DateTime.utc(2026, 6, 1, 0, 0)), isTrue);
      expect(daily.matches(DateTime.utc(2026, 6, 1, 0, 5)), isFalse);
    });

    test('computes nextOccurrence accurately including leap days', () {
      final weekdayMorning = CronSchedule.parse('0 9 * * 1-5');
      // Friday 2026-06-05 09:30 -> next weekday 09:00 is Monday 2026-06-08 09:00.
      final next =
          weekdayMorning.nextOccurrence(DateTime.utc(2026, 6, 5, 9, 30));
      expect(next, equals(DateTime.utc(2026, 6, 8, 9, 0)));

      final leapDay = CronSchedule.parse('0 0 29 2 *');
      final nextLeap = leapDay.nextOccurrence(DateTime.utc(2025, 1, 1, 0, 0));
      expect(nextLeap, equals(DateTime.utc(2028, 2, 29, 0, 0)));
    });

    test('throws FormatException on malformed cron expressions', () {
      expect(() => CronSchedule.parse('* * *'), throwsFormatException);
      expect(() => CronSchedule.parse('60 * * * *'), throwsFormatException);
      expect(() => CronSchedule.parse('*/0 * * * *'), throwsFormatException);
      expect(() => CronSchedule.parse('10-5 * * * *'), throwsFormatException);
    });
  });

  group('CronScheduler overlap policies and lifecycle', () {
    test('skipIfRunning skips overlapping triggers and tracks skippedRuns',
        () async {
      final gate = Completer<void>();
      var executions = 0;

      final scheduler = CronScheduler();
      final job = scheduler.cron(
        'sync',
        '*/5 * * * *',
        () async {
          executions++;
          await gate.future;
        },
        overlapPolicy: JobOverlapPolicy.skipIfRunning,
      );

      // Start first run without awaiting gate.
      final firstRun = scheduler.evaluateAt(DateTime.utc(2026, 6, 1, 10, 0));
      expect(job.isRunning, isTrue);
      expect(job.activeRuns, equals(1));

      // Trigger overlapping ticks while firstRun is still awaiting gate.
      await scheduler.evaluateAt(DateTime.utc(2026, 6, 1, 10, 5));
      await scheduler.evaluateAt(DateTime.utc(2026, 6, 1, 10, 10));
      expect(executions, equals(1));
      expect(job.skippedRuns, equals(2));

      gate.complete();
      await firstRun;

      expect(job.isRunning, isFalse);
      expect(job.completedRuns, equals(1));

      // Subsequent tick runs normally.
      await scheduler.evaluateAt(DateTime.utc(2026, 6, 1, 10, 15));
      expect(executions, equals(2));
      expect(job.completedRuns, equals(2));
    });

    test('queueSingle queues at most one follow-up run and skips extras',
        () async {
      final gates = <Completer<void>>[Completer<void>(), Completer<void>()];
      var executions = 0;

      final scheduler = CronScheduler();
      final job = scheduler.every(
        'queued_job',
        const Duration(seconds: 10),
        () async {
          final index = executions++;
          await gates[index].future;
        },
        overlapPolicy: JobOverlapPolicy.queueSingle,
      );

      final firstRun = scheduler.runNow('queued_job');
      // First overlapping trigger is queued; second is skipped.
      await scheduler.runNow('queued_job');
      await scheduler.runNow('queued_job');

      expect(job.queuedRuns, equals(1));
      expect(job.skippedRuns, equals(1));
      expect(executions, equals(1));

      // Release first run -> queued second run starts automatically.
      gates[0].complete();
      await firstRun;
      await pumpEventQueue();

      expect(executions, equals(2));
      expect(job.isRunning, isTrue);

      gates[1].complete();
      await scheduler.stop();
      expect(job.completedRuns, equals(2));
    });

    test('allowConcurrent permits overlapping runs and isolates errors',
        () async {
      final gate = Completer<void>();
      var failedOnce = false;
      final errors = <String>[];

      final scheduler = CronScheduler(
        onError: (String name, Object err, StackTrace st) {
          errors.add('$name:$err');
        },
      );

      final job = scheduler.every(
        'concurrent',
        const Duration(seconds: 1),
        () async {
          if (!failedOnce) {
            failedOnce = true;
            throw StateError('transient boom');
          }
          await gate.future;
        },
        overlapPolicy: JobOverlapPolicy.allowConcurrent,
      );

      await scheduler.runNow('concurrent');
      expect(job.failedRuns, equals(1));
      expect(job.lastError, isA<StateError>());
      expect(errors, hasLength(1));

      final r1 = scheduler.runNow('concurrent');
      final r2 = scheduler.runNow('concurrent');
      expect(job.activeRuns, equals(2));

      gate.complete();
      await Future.wait(<Future<void>>[r1, r2]);
      expect(job.completedRuns, equals(2));
    });

    test(
        'integrates with Zest lifecycle (starts on boot, stops cleanly on shutdown)',
        () async {
      var ticks = 0;
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      );

      final scheduler = app.useScheduler()
        ..every(
          'heartbeat',
          const Duration(milliseconds: 15),
          () => ticks++,
          runImmediately: true,
        );

      expect(scheduler.isRunning, isFalse);
      await app.boot();
      expect(scheduler.isRunning, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(ticks, greaterThanOrEqualTo(2));

      await app.shutdown();
      expect(scheduler.isRunning, isFalse);
      final ticksAtStop = ticks;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(ticks, equals(ticksAtStop));
    });
  });
}
