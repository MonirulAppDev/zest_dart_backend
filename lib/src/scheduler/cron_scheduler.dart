import 'dart:async';

import '../core/lifecycle.dart';
import '../di/disposable.dart';

/// Controls how [CronScheduler] handles a trigger when a previous execution of
/// the same job is still running.
enum JobOverlapPolicy {
  /// Skip overlapping triggers while a run is active and increment
  /// [ScheduledJob.skippedRuns].
  skipIfRunning,

  /// Queue at most one pending follow-up execution behind the active run;
  /// additional triggers beyond the single queued slot are skipped.
  queueSingle,

  /// Allow multiple overlapping executions to run concurrently.
  allowConcurrent,
}

/// Callback signature for scheduled job errors.
typedef ScheduledJobErrorHandler = void Function(
  String jobName,
  Object error,
  StackTrace stackTrace,
);

/// Parsed 5-field POSIX cron schedule (`minute hour dayOfMonth month dayOfWeek`).
///
/// Supports `*`, `*/step`, single values, ranges `a-b`, stepped ranges `a-b/n`,
/// comma-separated lists, month/weekday names (`jan-dec`, `sun-sat`), and
/// standard presets (`@hourly`, `@daily`, `@midnight`, `@weekly`, `@monthly`,
/// `@yearly`, `@annually`).
class CronSchedule {
  CronSchedule._({
    required this.expression,
    required Set<int> minutes,
    required Set<int> hours,
    required Set<int> daysOfMonth,
    required Set<int> months,
    required Set<int> daysOfWeek,
    required bool dayOfMonthWildcard,
    required bool dayOfWeekWildcard,
  })  : minutes = Set<int>.unmodifiable(minutes),
        hours = Set<int>.unmodifiable(hours),
        daysOfMonth = Set<int>.unmodifiable(daysOfMonth),
        months = Set<int>.unmodifiable(months),
        daysOfWeek = Set<int>.unmodifiable(daysOfWeek),
        _dayOfMonthWildcard = dayOfMonthWildcard,
        _dayOfWeekWildcard = dayOfWeekWildcard;

  /// Parses [expression] into an immutable [CronSchedule].
  ///
  /// Throws [FormatException] if the expression is malformed or contains
  /// out-of-range fields.
  factory CronSchedule.parse(String expression) {
    final trimmed = expression.trim();
    final expanded = _presets[trimmed.toLowerCase()] ?? trimmed;
    final parts = expanded.split(RegExp(r'\s+'));
    if (parts.length != 5) {
      throw FormatException(
        'Invalid cron expression "$expression": expected 5 fields '
        '(minute hour dayOfMonth month dayOfWeek).',
      );
    }

    final minutes = _parseField(parts[0], min: 0, max: 59);
    final hours = _parseField(parts[1], min: 0, max: 23);
    final daysOfMonth = _parseField(parts[2], min: 1, max: 31);
    final months = _parseField(
      parts[3],
      min: 1,
      max: 12,
      aliases: _monthAliases,
    );
    final rawWeekdays = _parseField(
      parts[4],
      min: 0,
      max: 7,
      aliases: _weekdayAliases,
    );
    // Normalize Sunday '7' -> '0' so matching aligns with DateTime.weekday % 7.
    final daysOfWeek = rawWeekdays.map((int d) => d == 7 ? 0 : d).toSet();

    return CronSchedule._(
      expression: expression,
      minutes: minutes,
      hours: hours,
      daysOfMonth: daysOfMonth,
      months: months,
      daysOfWeek: daysOfWeek,
      dayOfMonthWildcard: parts[2] == '*',
      dayOfWeekWildcard: parts[4] == '*',
    );
  }

  static const Map<String, String> _presets = <String, String>{
    '@yearly': '0 0 1 1 *',
    '@annually': '0 0 1 1 *',
    '@monthly': '0 0 1 * *',
    '@weekly': '0 0 * * 0',
    '@daily': '0 0 * * *',
    '@midnight': '0 0 * * *',
    '@hourly': '0 * * * *',
  };

  static const Map<String, int> _monthAliases = <String, int>{
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };

  static const Map<String, int> _weekdayAliases = <String, int>{
    'sun': 0,
    'mon': 1,
    'tue': 2,
    'wed': 3,
    'thu': 4,
    'fri': 5,
    'sat': 6,
  };

  /// Original expression string.
  final String expression;

  /// Matching minutes (`0..59`).
  final Set<int> minutes;

  /// Matching hours (`0..23`).
  final Set<int> hours;

  /// Matching days of month (`1..31`).
  final Set<int> daysOfMonth;

  /// Matching months (`1..12`).
  final Set<int> months;

  /// Matching days of week (`0..6`, where `0` is Sunday).
  final Set<int> daysOfWeek;

  final bool _dayOfMonthWildcard;
  final bool _dayOfWeekWildcard;

  /// Returns `true` if [time] matches every field of this cron schedule.
  bool matches(DateTime time) {
    return months.contains(time.month) &&
        _matchesDay(time) &&
        hours.contains(time.hour) &&
        minutes.contains(time.minute);
  }

  /// Returns the earliest [DateTime] strictly after [after] (minute precision)
  /// that satisfies this cron schedule.
  DateTime nextOccurrence(DateTime after) {
    var candidate = _makeDateTime(
      after.isUtc,
      after.year,
      after.month,
      after.day,
      after.hour,
      after.minute,
    ).add(const Duration(minutes: 1));

    final maxYear = after.year + 8;
    while (candidate.year <= maxYear) {
      if (!months.contains(candidate.month)) {
        final nextMonth = candidate.month == 12 ? 1 : candidate.month + 1;
        final nextYear =
            candidate.month == 12 ? candidate.year + 1 : candidate.year;
        candidate =
            _makeDateTime(candidate.isUtc, nextYear, nextMonth, 1, 0, 0);
        continue;
      }

      if (!_matchesDay(candidate)) {
        candidate = _makeDateTime(
          candidate.isUtc,
          candidate.year,
          candidate.month,
          candidate.day,
          0,
          0,
        ).add(const Duration(days: 1));
        continue;
      }

      if (!hours.contains(candidate.hour)) {
        candidate = _makeDateTime(
          candidate.isUtc,
          candidate.year,
          candidate.month,
          candidate.day,
          candidate.hour,
          0,
        ).add(const Duration(hours: 1));
        continue;
      }

      if (!minutes.contains(candidate.minute)) {
        candidate = candidate.add(const Duration(minutes: 1));
        continue;
      }

      return candidate;
    }

    throw StateError(
      'Unable to find next occurrence within 8 years for "$expression".',
    );
  }

  bool _matchesDay(DateTime time) {
    final domMatch = daysOfMonth.contains(time.day);
    final dowMatch = daysOfWeek.contains(time.weekday % 7);

    // POSIX cron rule: when both day-of-month and day-of-week are restricted,
    // either matching satisfies the day filter.
    if (!_dayOfMonthWildcard && !_dayOfWeekWildcard) {
      return domMatch || dowMatch;
    }
    return domMatch && dowMatch;
  }

  static DateTime _makeDateTime(
    bool isUtc,
    int year,
    int month,
    int day,
    int hour,
    int minute,
  ) {
    return isUtc
        ? DateTime.utc(year, month, day, hour, minute)
        : DateTime(year, month, day, hour, minute);
  }

  static Set<int> _parseField(
    String rawField, {
    required int min,
    required int max,
    Map<String, int>? aliases,
  }) {
    final result = <int>{};
    for (final rawItem in rawField.split(',')) {
      final item = rawItem.trim().toLowerCase();
      if (item.isEmpty) {
        throw FormatException('Empty cron segment in "$rawField".');
      }

      final slashParts = item.split('/');
      if (slashParts.length > 2) {
        throw FormatException('Invalid cron step syntax in "$rawItem".');
      }

      final step = slashParts.length == 2 ? int.tryParse(slashParts[1]) : 1;
      if (step == null || step <= 0) {
        throw FormatException('Invalid cron step value in "$rawItem".');
      }

      final rangePart = slashParts[0];
      late final int rangeStart;
      late final int rangeEnd;

      if (rangePart == '*') {
        rangeStart = min;
        rangeEnd = max;
      } else if (rangePart.contains('-')) {
        final bounds = rangePart.split('-');
        if (bounds.length != 2) {
          throw FormatException('Invalid cron range in "$rawItem".');
        }
        rangeStart =
            _parseAtom(bounds[0], min: min, max: max, aliases: aliases);
        rangeEnd = _parseAtom(bounds[1], min: min, max: max, aliases: aliases);
        if (rangeStart > rangeEnd) {
          throw FormatException(
            'Cron range start ($rangeStart) exceeds end ($rangeEnd) in "$rawItem".',
          );
        }
      } else {
        final single =
            _parseAtom(rangePart, min: min, max: max, aliases: aliases);
        if (slashParts.length == 2) {
          rangeStart = single;
          rangeEnd = max;
        } else {
          result.add(single);
          continue;
        }
      }

      for (var value = rangeStart; value <= rangeEnd; value += step) {
        result.add(value);
      }
    }
    return result;
  }

  static int _parseAtom(
    String token, {
    required int min,
    required int max,
    Map<String, int>? aliases,
  }) {
    final cleaned = token.trim().toLowerCase();
    final mapped = aliases?[cleaned] ?? int.tryParse(cleaned);
    if (mapped == null || mapped < min || mapped > max) {
      throw FormatException(
        'Cron value "$token" out of allowed range [$min..$max].',
      );
    }
    return mapped;
  }
}

/// Represents a registered background job managed by [CronScheduler].
class ScheduledJob {
  ScheduledJob._({
    required this.name,
    required this.overlapPolicy,
    required FutureOr<void> Function() task,
    this.interval,
    this.cronSchedule,
    this.runImmediately = false,
  }) : _task = task;

  /// Unique job identifier.
  final String name;

  /// Overlap behavior applied when a trigger fires while a run is active.
  final JobOverlapPolicy overlapPolicy;

  /// Fixed interval for interval-based jobs, or `null` for cron jobs.
  final Duration? interval;

  /// Parsed cron schedule for cron jobs, or `null` for interval jobs.
  final CronSchedule? cronSchedule;

  /// Whether an interval job triggers once immediately on `start()`.
  final bool runImmediately;

  final FutureOr<void> Function() _task;
  final Set<Future<void>> _activeFutures = <Future<void>>{};

  Timer? _timer;
  bool _queuedFollowUp = false;
  int _completedRuns = 0;
  int _failedRuns = 0;
  int _skippedRuns = 0;
  int _queuedRuns = 0;
  DateTime? _lastRunAt;
  Object? _lastError;

  /// Number of currently executing runs of this job.
  int get activeRuns => _activeFutures.length;

  /// Whether at least one execution is currently active.
  bool get isRunning => _activeFutures.isNotEmpty;

  /// Total completed executions without throwing.
  int get completedRuns => _completedRuns;

  /// Total failed executions.
  int get failedRuns => _failedRuns;

  /// Total triggers skipped due to [JobOverlapPolicy].
  int get skippedRuns => _skippedRuns;

  /// Total runs queued behind an active execution under
  /// [JobOverlapPolicy.queueSingle].
  int get queuedRuns => _queuedRuns;

  /// Timestamp of the most recent execution start, if any.
  DateTime? get lastRunAt => _lastRunAt;

  /// Most recent error thrown by this job, if any.
  Object? get lastError => _lastError;

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }
}

/// Cron and interval background job scheduler with overlap protection and
/// [ZestLifecycle] / [AsyncDisposable] integration.
class CronScheduler implements ZestLifecycle, AsyncDisposable {
  /// Creates a [CronScheduler].
  ///
  /// Supply [clock] for deterministic schedule evaluation in tests.
  CronScheduler({
    DateTime Function()? clock,
    ScheduledJobErrorHandler? onError,
  })  : _clock = clock ?? DateTime.now,
        _onError = onError;

  final DateTime Function() _clock;
  final ScheduledJobErrorHandler? _onError;
  final Map<String, ScheduledJob> _jobs = <String, ScheduledJob>{};

  bool _running = false;
  bool _stopping = false;

  /// Whether the scheduler is currently active.
  bool get isRunning => _running;

  /// Unmodifiable list of all registered [ScheduledJob] instances.
  List<ScheduledJob> get jobs => List<ScheduledJob>.unmodifiable(_jobs.values);

  /// Returns the registered [ScheduledJob] for [name], or `null` if absent.
  ScheduledJob? job(String name) => _jobs[name];

  /// Unregisters and cancels the timer for the scheduled job named [name].
  ///
  /// Returns `true` if a job with [name] was found and removed.
  bool remove(String name) {
    final removed = _jobs.remove(name);
    if (removed == null) {
      return false;
    }
    removed._cancelTimer();
    removed._queuedFollowUp = false;
    return true;
  }

  /// Registers a periodic interval job running every [interval].
  ScheduledJob every(
    String name,
    Duration interval,
    FutureOr<void> Function() task, {
    JobOverlapPolicy overlapPolicy = JobOverlapPolicy.skipIfRunning,
    bool runImmediately = false,
  }) {
    if (interval <= Duration.zero) {
      throw ArgumentError.value(
        interval,
        'interval',
        'Interval must be greater than Duration.zero.',
      );
    }
    final registered = _registerJob(
      ScheduledJob._(
        name: name,
        overlapPolicy: overlapPolicy,
        task: task,
        interval: interval,
        runImmediately: runImmediately,
      ),
    );
    if (_running) {
      _scheduleIntervalJob(registered);
    }
    return registered;
  }

  /// Registers a 5-field cron expression (or preset) job.
  ScheduledJob cron(
    String name,
    String expression,
    FutureOr<void> Function() task, {
    JobOverlapPolicy overlapPolicy = JobOverlapPolicy.skipIfRunning,
  }) {
    final schedule = CronSchedule.parse(expression);
    final registered = _registerJob(
      ScheduledJob._(
        name: name,
        overlapPolicy: overlapPolicy,
        task: task,
        cronSchedule: schedule,
      ),
    );
    if (_running) {
      _scheduleNextCronTick(registered);
    }
    return registered;
  }

  /// Starts scheduling timers for all registered jobs (idempotent).
  void start() {
    if (_running) {
      return;
    }
    _stopping = false;
    _running = true;
    for (final job in _jobs.values) {
      if (job.interval != null) {
        _scheduleIntervalJob(job);
      } else if (job.cronSchedule != null) {
        _scheduleNextCronTick(job);
      }
    }
  }

  /// Stops all pending timers and waits for active job executions to finish
  /// (bounded by [timeout] if provided).
  Future<void> stop({Duration? timeout}) async {
    _stopping = true;
    _running = false;

    for (final job in _jobs.values) {
      job._cancelTimer();
      job._queuedFollowUp = false;
    }

    final activeFutures = <Future<void>>[
      for (final job in _jobs.values) ...job._activeFutures,
    ];
    if (activeFutures.isEmpty) {
      return;
    }

    final waitAll = Future.wait<void>(activeFutures);
    if (timeout != null) {
      try {
        await waitAll.timeout(timeout);
      } on TimeoutException {
        // Respect bounded shutdown timeout.
      }
    } else {
      await waitAll;
    }
  }

  /// Manually triggers the job named [jobName], respecting its
  /// [JobOverlapPolicy].
  Future<void> runNow(String jobName) {
    final target = _jobs[jobName];
    if (target == null) {
      throw ArgumentError.value(
        jobName,
        'jobName',
        'No scheduled job registered with name "$jobName".',
      );
    }
    return _triggerJob(target, _clock());
  }

  /// Evaluates all registered cron jobs against [timestamp], triggering any
  /// matching schedules (respecting [JobOverlapPolicy]).
  Future<void> evaluateAt(DateTime timestamp) async {
    final futures = <Future<void>>[];
    for (final job in _jobs.values) {
      final schedule = job.cronSchedule;
      if (schedule != null && schedule.matches(timestamp)) {
        futures.add(_triggerJob(job, timestamp));
      }
    }
    if (futures.isNotEmpty) {
      await Future.wait<void>(futures);
    }
  }

  @override
  void onInit() => start();

  @override
  Future<void> onShutdown() => stop();

  @override
  Future<void> dispose() => stop();

  ScheduledJob _registerJob(ScheduledJob job) {
    if (job.name.trim().isEmpty) {
      throw ArgumentError.value(job.name, 'name', 'Job name cannot be empty.');
    }
    if (_jobs.containsKey(job.name)) {
      throw ArgumentError.value(
        job.name,
        'name',
        'A scheduled job named "${job.name}" is already registered.',
      );
    }
    _jobs[job.name] = job;
    return job;
  }

  void _scheduleIntervalJob(ScheduledJob job) {
    job._cancelTimer();
    final interval = job.interval!;
    if (job.runImmediately) {
      unawaited(_triggerJob(job, _clock()));
    }
    job._timer = Timer.periodic(interval, (_) {
      if (!_running || _stopping) {
        return;
      }
      unawaited(_triggerJob(job, _clock()));
    });
  }

  void _scheduleNextCronTick(ScheduledJob job) {
    job._cancelTimer();
    if (!_running || _stopping) {
      return;
    }
    final now = _clock();
    final next = job.cronSchedule!.nextOccurrence(now);
    final delay = next.difference(now);
    final safeDelay = delay.isNegative ? Duration.zero : delay;

    job._timer = Timer(safeDelay, () async {
      if (!_running || _stopping) {
        return;
      }
      unawaited(_triggerJob(job, next));
      _scheduleNextCronTick(job);
    });
  }

  Future<void> _triggerJob(ScheduledJob job, DateTime triggeredAt) {
    if (job.activeRuns > 0) {
      switch (job.overlapPolicy) {
        case JobOverlapPolicy.skipIfRunning:
          job._skippedRuns++;
          return Future<void>.value();
        case JobOverlapPolicy.queueSingle:
          if (!job._queuedFollowUp) {
            job._queuedFollowUp = true;
            job._queuedRuns++;
          } else {
            job._skippedRuns++;
          }
          return Future<void>.value();
        case JobOverlapPolicy.allowConcurrent:
          break;
      }
    }

    return _executeJobRun(job, triggeredAt);
  }

  Future<void> _executeJobRun(ScheduledJob job, DateTime startedAt) {
    job._lastRunAt = startedAt;
    late final Future<void> runFuture;

    runFuture = Future<void>.sync(job._task).then(
      (_) {
        job._completedRuns++;
      },
      onError: (Object error, StackTrace stackTrace) {
        job._failedRuns++;
        job._lastError = error;
        _onError?.call(job.name, error, stackTrace);
      },
    ).whenComplete(() {
      job._activeFutures.remove(runFuture);
      if (!_stopping && job._queuedFollowUp && job.activeRuns == 0) {
        job._queuedFollowUp = false;
        unawaited(_executeJobRun(job, _clock()));
      }
    });

    job._activeFutures.add(runFuture);
    return runFuture;
  }
}
