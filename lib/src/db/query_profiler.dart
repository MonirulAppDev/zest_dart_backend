import 'dart:async';

import 'package:meta/meta.dart';

import 'dialect.dart';
import 'driver.dart';
import 'query_builder.dart';

/// Immutable telemetry record for a single executed SQL query.
@immutable
class QueryLogEntry {
  /// Creates a [QueryLogEntry].
  QueryLogEntry({
    required this.sql,
    List<Object?> parameters = const <Object?>[],
    required this.duration,
    required this.timestamp,
    this.dialectName,
    this.rowCount,
    this.affectedRows,
    this.error,
  }) : parameters = List<Object?>.unmodifiable(parameters);

  /// Parameterized SQL statement that executed.
  final String sql;

  /// Bound positional parameters supplied to [sql].
  final List<Object?> parameters;

  /// Measured wall-clock execution duration.
  final Duration duration;

  /// UTC timestamp when the query started.
  final DateTime timestamp;

  /// SQL dialect name (`postgres`, `mysql`, `sqlite`), if known.
  final String? dialectName;

  /// Number of result rows returned, if applicable.
  final int? rowCount;

  /// Number of affected rows reported by the driver, if applicable.
  final int? affectedRows;

  /// Error thrown by the driver when execution failed, if any.
  final Object? error;

  /// Returns `true` when execution threw an error.
  bool get hasError => error != null;

  /// Serializes this entry to a JSON-friendly structured map.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'sql': sql,
        'parameters': parameters,
        'durationMs': duration.inMicroseconds / 1000.0,
        'timestamp': timestamp.toUtc().toIso8601String(),
        if (dialectName != null) 'dialect': dialectName,
        if (rowCount != null) 'rowCount': rowCount,
        if (affectedRows != null) 'affectedRows': affectedRows,
        if (error != null) 'error': '$error',
      };
}

/// Callback invoked whenever a query completes under [QueryProfiler].
typedef QueryLogCallback = void Function(QueryLogEntry entry);

/// Callback invoked when repeated identical query shapes suggest an N+1 loop.
typedef NPlusOneHintCallback = void Function(String sqlPattern, int count);

/// Lightweight SQL query profiler capturing statements, parameters, durations,
/// slow-query alerts, and simple N+1 query pattern hints.
class QueryProfiler {
  /// Creates a [QueryProfiler].
  QueryProfiler({
    this.slowQueryThreshold = const Duration(milliseconds: 100),
    this.maxEntries = 500,
    this.nPlusOneThreshold = 5,
    this.onQuery,
    this.onSlowQuery,
    this.onPotentialNPlusOne,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    RangeError.checkNotNegative(maxEntries, 'maxEntries');
    if (nPlusOneThreshold < 1) {
      throw RangeError.value(
        nPlusOneThreshold,
        'nPlusOneThreshold',
        'nPlusOneThreshold must be >= 1.',
      );
    }
  }

  /// Execution time threshold at or above which [onSlowQuery] is invoked.
  final Duration slowQueryThreshold;

  /// Maximum number of recent entries retained in [entries].
  final int maxEntries;

  /// Repeated parameterized query streak triggering [onPotentialNPlusOne].
  final int nPlusOneThreshold;

  /// Optional observer invoked for every executed query.
  final QueryLogCallback? onQuery;

  /// Optional observer invoked when `entry.duration >= slowQueryThreshold`.
  final QueryLogCallback? onSlowQuery;

  /// Optional hint callback fired when identical query shapes repeat in a
  /// potential N+1 pattern.
  final NPlusOneHintCallback? onPotentialNPlusOne;

  final DateTime Function() _clock;
  final List<QueryLogEntry> _entries = <QueryLogEntry>[];

  int _totalQueries = 0;
  Duration _totalDuration = Duration.zero;
  String? _lastShape;
  int _consecutiveSameShape = 0;
  bool _hintEmittedForStreak = false;

  /// Unmodifiable snapshot of recorded query log entries (oldest to newest).
  List<QueryLogEntry> get entries => List<QueryLogEntry>.unmodifiable(_entries);

  /// All retained entries whose duration meets or exceeds [slowQueryThreshold].
  List<QueryLogEntry> get slowQueries => List<QueryLogEntry>.unmodifiable(
        _entries.where(
          (QueryLogEntry e) => e.duration >= slowQueryThreshold,
        ),
      );

  /// Total count of profiled queries (even if older entries were evicted).
  int get totalQueries => _totalQueries;

  /// Cumulative execution duration across all profiled queries.
  Duration get totalDuration => _totalDuration;

  /// Records a completed [entry] directly and evaluates slow/N+1 hooks.
  void record(QueryLogEntry entry) {
    _totalQueries++;
    _totalDuration += entry.duration;

    if (maxEntries > 0) {
      if (_entries.length >= maxEntries) {
        _entries.removeAt(0);
      }
      _entries.add(entry);
    }

    onQuery?.call(entry);
    if (entry.duration >= slowQueryThreshold) {
      onSlowQuery?.call(entry);
    }

    _checkPotentialNPlusOne(entry.sql);
  }

  /// Measures execution of [action] for [sql] + [parameters] and records its
  /// resulting [QueryLogEntry].
  Future<QueryResult> measure(
    String sql,
    List<Object?> parameters,
    Future<QueryResult> Function() action, {
    String? dialectName,
  }) async {
    final startedAt = _clock().toUtc();
    final stopwatch = Stopwatch()..start();
    try {
      final result = await action();
      stopwatch.stop();
      record(
        QueryLogEntry(
          sql: sql,
          parameters: parameters,
          duration: stopwatch.elapsed,
          timestamp: startedAt,
          dialectName: dialectName,
          rowCount: result.rows.length,
          affectedRows: result.affectedRows,
        ),
      );
      return result;
    } catch (error) {
      stopwatch.stop();
      record(
        QueryLogEntry(
          sql: sql,
          parameters: parameters,
          duration: stopwatch.elapsed,
          timestamp: startedAt,
          dialectName: dialectName,
          error: error,
        ),
      );
      rethrow;
    }
  }

  /// Clears all stored entries and resets counters and N+1 streak detection.
  void clear() {
    _entries.clear();
    _totalQueries = 0;
    _totalDuration = Duration.zero;
    _lastShape = null;
    _consecutiveSameShape = 0;
    _hintEmittedForStreak = false;
  }

  void _checkPotentialNPlusOne(String sql) {
    final callback = onPotentialNPlusOne;
    if (callback == null) {
      return;
    }
    final shape = _normalizeSqlShape(sql);
    if (!shape.startsWith('SELECT ')) {
      _resetStreak();
      return;
    }

    if (_lastShape == shape) {
      _consecutiveSameShape++;
    } else {
      _lastShape = shape;
      _consecutiveSameShape = 1;
      _hintEmittedForStreak = false;
    }

    if (!_hintEmittedForStreak && _consecutiveSameShape >= nPlusOneThreshold) {
      _hintEmittedForStreak = true;
      callback(shape, _consecutiveSameShape);
    }
  }

  void _resetStreak() {
    _lastShape = null;
    _consecutiveSameShape = 0;
    _hintEmittedForStreak = false;
  }

  static String _normalizeSqlShape(String sql) {
    return sql
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\$\d+'), '?')
        .toUpperCase();
  }
}

/// Transparent delegating [SqlPool] wrapper that records every query,
/// connection execution, and transaction query into [profiler].
class ProfiledSqlPool extends SqlPool {
  /// Wraps [inner] with [profiler].
  ProfiledSqlPool(this.inner, this.profiler);

  /// Underlying SQL pool.
  final SqlPool inner;

  /// Target profiler receiving query metrics.
  final QueryProfiler profiler;

  @override
  SqlDialect get dialect => inner.dialect;

  @override
  Future<SqlConnection> acquire() async {
    final conn = await inner.acquire();
    return _ProfiledSqlConnection(conn, profiler);
  }

  @override
  Future<void> release(SqlConnection connection) {
    if (connection is _ProfiledSqlConnection) {
      return inner.release(connection._inner);
    }
    return inner.release(connection);
  }

  @override
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) {
    return profiler.measure(
      sql,
      parameters,
      () => inner.execute(sql, parameters),
      dialectName: dialect.name,
    );
  }

  @override
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  ) {
    return inner.runInTransaction<R>(
      (SqlTransaction tx) => action(_ProfiledSqlTransaction(tx, profiler)),
    );
  }

  @override
  Future<void> close() => inner.close();
}

/// Convenience extension wrapping any [SqlPool] with a [QueryProfiler].
extension SqlPoolProfilerExtension on SqlPool {
  /// Returns a [ProfiledSqlPool] delegating all operations to `this` while
  /// recording query telemetry in [profiler].
  ProfiledSqlPool withProfiler(QueryProfiler profiler) =>
      ProfiledSqlPool(this, profiler);
}

class _ProfiledSqlConnection implements SqlConnection {
  _ProfiledSqlConnection(this._inner, this._profiler);

  final SqlConnection _inner;
  final QueryProfiler _profiler;

  @override
  SqlDialect get dialect => _inner.dialect;

  @override
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) {
    return _profiler.measure(
      sql,
      parameters,
      () => _inner.execute(sql, parameters),
      dialectName: dialect.name,
    );
  }

  @override
  Future<QueryResult> queryCompiled(CompiledQuery query) =>
      execute(query.sql, query.parameters);

  @override
  Future<void> close() => _inner.close();
}

final class _ProfiledSqlTransaction extends _ProfiledSqlConnection
    implements SqlTransaction {
  _ProfiledSqlTransaction(this._tx, QueryProfiler profiler)
      : super(_tx, profiler);

  final SqlTransaction _tx;

  @override
  Future<void> commit() => _tx.commit();

  @override
  Future<void> rollback() => _tx.rollback();
}
