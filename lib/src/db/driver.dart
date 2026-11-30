import 'dart:async';

import 'package:meta/meta.dart';

import '../core/lifecycle.dart';
import '../di/disposable.dart';
import 'dialect.dart';
import 'query_builder.dart';

/// Result returned by executing a SQL statement against [SqlConnection] or
/// [SqlPool].
@immutable
class QueryResult {
  /// Creates a [QueryResult].
  QueryResult({
    List<Map<String, dynamic>> rows = const <Map<String, dynamic>>[],
    this.affectedRows = 0,
    this.insertId,
  }) : rows = List<Map<String, dynamic>>.unmodifiable(
          rows.map(
            (Map<String, dynamic> row) =>
                Map<String, dynamic>.unmodifiable(row),
          ),
        );

  /// Result rows returned by a `SELECT` or `RETURNING` clause.
  final List<Map<String, dynamic>> rows;

  /// Number of rows inserted, updated, or deleted.
  final int affectedRows;

  /// Last auto-generated primary key ID (used by dialects like MySQL when
  /// `RETURNING` is unsupported).
  final Object? insertId;

  /// Whether [rows] is empty.
  bool get isEmpty => rows.isEmpty;

  /// Whether [rows] contains at least one row.
  bool get isNotEmpty => rows.isNotEmpty;

  /// Returns the first row, or `null` if [rows] is empty.
  Map<String, dynamic>? get firstOrNull => rows.isEmpty ? null : rows.first;
}

/// Active database connection contract implemented by driver adapters and
/// [InMemorySqlDriver].
abstract interface class SqlConnection {
  /// SQL dialect used by this connection.
  SqlDialect get dialect;

  /// Executes a parameterized SQL statement.
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]);

  /// Executes a pre-compiled [CompiledQuery].
  Future<QueryResult> queryCompiled(CompiledQuery query);

  /// Releases this connection back to its pool or closes it.
  Future<void> close();
}

/// Active database transaction supporting atomic [commit] and [rollback].
abstract interface class SqlTransaction implements SqlConnection {
  /// Commits all changes made inside this transaction.
  Future<void> commit();

  /// Discards all changes made inside this transaction.
  Future<void> rollback();
}

/// Managed SQL connection pool integrated with [ZestLifecycle] and
/// [AsyncDisposable].
abstract class SqlPool implements ZestLifecycle, AsyncDisposable {
  /// Creates a [SqlPool] backed by custom connection/transaction callbacks,
  /// enabling zero-bloat adapter integration for `postgres`, `mysql_client`,
  /// `mysql1`, or `sqlite3`.
  factory SqlPool.adapter({
    required SqlDialect dialect,
    required Future<SqlConnection> Function() acquireConnection,
    Future<void> Function(SqlConnection connection)? releaseConnection,
    Future<SqlTransaction> Function(SqlConnection connection)? beginTransaction,
    Future<void> Function()? closePool,
  }) = _AdapterSqlPool;

  /// Creates an empty base [SqlPool].
  const SqlPool();

  /// Dialect used for query compilation and quoting.
  SqlDialect get dialect;

  /// Acquires a connection from the pool.
  Future<SqlConnection> acquire();

  /// Returns a previously acquired [connection] back to the pool.
  Future<void> release(SqlConnection connection);

  /// Convenience helper acquiring a connection, running [execute], and
  /// releasing the connection safely.
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) async {
    final conn = await acquire();
    try {
      return await conn.execute(sql, parameters);
    } finally {
      await release(conn);
    }
  }

  /// Convenience helper executing a [CompiledQuery] through the pool.
  Future<QueryResult> queryCompiled(CompiledQuery query) =>
      execute(query.sql, query.parameters);

  /// Runs [action] inside a transaction, committing on success and rolling
  /// back on any thrown error before rethrowing.
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  );

  /// Closes all pooled connections.
  Future<void> close();

  @override
  Future<void> onInit() => Future<void>.value();

  @override
  Future<void> onShutdown() => close();

  @override
  Future<void> dispose() => close();
}

final class _AdapterSqlPool extends SqlPool {
  _AdapterSqlPool({
    required this.dialect,
    required Future<SqlConnection> Function() acquireConnection,
    Future<void> Function(SqlConnection connection)? releaseConnection,
    Future<SqlTransaction> Function(SqlConnection connection)? beginTransaction,
    Future<void> Function()? closePool,
  })  : _acquireConnection = acquireConnection,
        _releaseConnection = releaseConnection,
        _beginTransaction = beginTransaction,
        _closePool = closePool;

  @override
  final SqlDialect dialect;
  final Future<SqlConnection> Function() _acquireConnection;
  final Future<void> Function(SqlConnection connection)? _releaseConnection;
  final Future<SqlTransaction> Function(SqlConnection connection)?
      _beginTransaction;
  final Future<void> Function()? _closePool;
  bool _closed = false;

  @override
  Future<SqlConnection> acquire() {
    if (_closed) {
      throw DatabaseException(
        message: 'SqlPool has been closed.',
        code: 'POOL_CLOSED',
      );
    }
    return _acquireConnection();
  }

  @override
  Future<void> release(SqlConnection connection) async {
    final releaser = _releaseConnection;
    if (releaser != null) {
      await releaser(connection);
    } else {
      await connection.close();
    }
  }

  @override
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  ) async {
    final conn = await acquire();
    final tx = _beginTransaction != null
        ? await _beginTransaction(conn)
        : _FallbackSqlTransaction(conn);
    if (_beginTransaction == null) {
      await tx.execute('BEGIN');
    }

    try {
      final result = await action(tx);
      await tx.commit();
      return result;
    } catch (_) {
      try {
        await tx.rollback();
      } catch (_) {
        // Preserve original exception when rollback also fails.
      }
      rethrow;
    } finally {
      await release(conn);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await _closePool?.call();
  }
}

final class _FallbackSqlTransaction implements SqlTransaction {
  _FallbackSqlTransaction(this._conn);

  final SqlConnection _conn;
  bool _finished = false;

  @override
  SqlDialect get dialect => _conn.dialect;

  @override
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) {
    if (_finished) {
      throw DatabaseException(
        message: 'Transaction has already completed.',
        code: 'TRANSACTION_COMPLETED',
      );
    }
    return _conn.execute(sql, parameters);
  }

  @override
  Future<QueryResult> queryCompiled(CompiledQuery query) =>
      execute(query.sql, query.parameters);

  @override
  Future<void> commit() async {
    if (_finished) {
      return;
    }
    _finished = true;
    await _conn.execute('COMMIT');
  }

  @override
  Future<void> rollback() async {
    if (_finished) {
      return;
    }
    _finished = true;
    await _conn.execute('ROLLBACK');
  }

  @override
  Future<void> close() => rollback();
}

/// Deterministic, SQL-supporting in-memory [SqlPool] driver designed for fast
/// unit and integration testing across [PostgresDialect], [MySqlDialect], and
/// [SqliteDialect] without external database servers.
class InMemorySqlDriver extends SqlPool {
  /// Creates an [InMemorySqlDriver] simulating [dialect] (defaults to
  /// [SqliteDialect]).
  InMemorySqlDriver({this.dialect = const SqliteDialect()});

  @override
  final SqlDialect dialect;

  final Map<String, _InMemoryTable> _tables = <String, _InMemoryTable>{};
  bool _closed = false;

  /// Whether [close] has been called.
  bool get isClosed => _closed;

  /// Exposes raw table names for inspection in tests.
  Set<String> get tableNames => Set<String>.unmodifiable(_tables.keys);

  void _ensureOpen() {
    if (_closed) {
      throw DatabaseException(
        message: 'InMemorySqlDriver has been closed.',
        code: 'POOL_CLOSED',
      );
    }
  }

  @override
  Future<SqlConnection> acquire() async {
    _ensureOpen();
    return _InMemoryConnection(this, _tables);
  }

  @override
  Future<void> release(SqlConnection connection) async {}

  @override
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  ) async {
    _ensureOpen();
    final snapshot = <String, _InMemoryTable>{
      for (final entry in _tables.entries) entry.key: entry.value.clone(),
    };
    final tx = _InMemoryTransaction(this, snapshot);

    try {
      final result = await action(tx);
      await tx.commit();
      return result;
    } catch (_) {
      await tx.rollback();
      rethrow;
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
  }

  void _commitSnapshot(Map<String, _InMemoryTable> snapshot) {
    _tables
      ..clear()
      ..addAll(snapshot);
  }
}

final class _InMemoryConnection implements SqlConnection {
  _InMemoryConnection(this._driver, this._store);

  final InMemorySqlDriver _driver;
  final Map<String, _InMemoryTable> _store;

  @override
  SqlDialect get dialect => _driver.dialect;

  @override
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) async {
    _driver._ensureOpen();
    return _InMemorySqlEngine.execute(_store, dialect, sql, parameters);
  }

  @override
  Future<QueryResult> queryCompiled(CompiledQuery query) =>
      execute(query.sql, query.parameters);

  @override
  Future<void> close() async {}
}

final class _InMemoryTransaction implements SqlTransaction {
  _InMemoryTransaction(this._driver, this._workingStore);

  final InMemorySqlDriver _driver;
  final Map<String, _InMemoryTable> _workingStore;
  bool _completed = false;

  @override
  SqlDialect get dialect => _driver.dialect;

  @override
  Future<QueryResult> execute(
    String sql, [
    List<Object?> parameters = const <Object?>[],
  ]) async {
    _driver._ensureOpen();
    if (_completed) {
      throw DatabaseException(
        message: 'Transaction has already completed.',
        code: 'TRANSACTION_COMPLETED',
      );
    }
    return _InMemorySqlEngine.execute(_workingStore, dialect, sql, parameters);
  }

  @override
  Future<QueryResult> queryCompiled(CompiledQuery query) =>
      execute(query.sql, query.parameters);

  @override
  Future<void> commit() async {
    if (_completed) {
      return;
    }
    _completed = true;
    _driver._commitSnapshot(_workingStore);
  }

  @override
  Future<void> rollback() async {
    _completed = true;
  }

  @override
  Future<void> close() => rollback();
}

final class _InMemoryTable {
  _InMemoryTable({
    required this.name,
    this.primaryKey,
    this.autoIncrement = false,
    int nextId = 1,
    List<Map<String, dynamic>>? rows,
  })  : _nextId = nextId,
        rows = rows ?? <Map<String, dynamic>>[];

  final String name;
  final String? primaryKey;
  final bool autoIncrement;
  int _nextId;
  final List<Map<String, dynamic>> rows;

  int allocateId() => _nextId++;

  _InMemoryTable clone() {
    return _InMemoryTable(
      name: name,
      primaryKey: primaryKey,
      autoIncrement: autoIncrement,
      nextId: _nextId,
      rows: rows
          .map((Map<String, dynamic> r) => Map<String, dynamic>.of(r))
          .toList(),
    );
  }
}

abstract final class _InMemorySqlEngine {
  static QueryResult execute(
    Map<String, _InMemoryTable> store,
    SqlDialect dialect,
    String sql,
    List<Object?> parameters,
  ) {
    final trimmed = sql.trim();
    final upper = trimmed.toUpperCase();

    if (upper.startsWith('CREATE TABLE')) {
      return _execCreateTable(store, trimmed);
    }
    if (upper.startsWith('DROP TABLE')) {
      return _execDropTable(store, trimmed);
    }
    if (upper.startsWith('INSERT INTO')) {
      return _execInsert(store, dialect, trimmed, parameters);
    }
    if (upper.startsWith('SELECT')) {
      return _execSelect(store, dialect, trimmed, parameters);
    }
    if (upper.startsWith('UPDATE')) {
      return _execUpdate(store, dialect, trimmed, parameters);
    }
    if (upper.startsWith('DELETE FROM')) {
      return _execDelete(store, dialect, trimmed, parameters);
    }
    if (upper == 'BEGIN' || upper == 'COMMIT' || upper == 'ROLLBACK') {
      return QueryResult();
    }

    throw DatabaseException(
      message: 'Unsupported SQL statement in InMemorySqlDriver: "$sql".',
      code: 'UNSUPPORTED_SQL',
    );
  }

  static QueryResult _execCreateTable(
    Map<String, _InMemoryTable> store,
    String sql,
  ) {
    final match = RegExp(
      r'^CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([^\s(]+)\s*\((.+)\)\s*;?$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (match == null) {
      throw DatabaseException(
        message: 'Invalid CREATE TABLE syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final tableName = _stripQuotes(match.group(1)!);
    final ifNotExists =
        RegExp(r'IF\s+NOT\s+EXISTS', caseSensitive: false).hasMatch(sql);
    if (store.containsKey(tableName)) {
      if (ifNotExists) {
        return QueryResult();
      }
      throw DatabaseException(
        message: 'Table "$tableName" already exists.',
        code: 'TABLE_ALREADY_EXISTS',
      );
    }

    String? pk;
    var autoInc = false;
    final defs = _splitTopLevelComma(match.group(2)!);
    for (final def in defs) {
      final upperDef = def.toUpperCase();
      if (upperDef.contains('PRIMARY KEY')) {
        final colToken = def.trim().split(RegExp(r'\s+')).first;
        pk = _stripQuotes(colToken);
        if (upperDef.contains('AUTOINCREMENT') ||
            upperDef.contains('AUTO_INCREMENT') ||
            upperDef.contains('SERIAL') ||
            upperDef.contains('INTEGER PRIMARY KEY')) {
          autoInc = true;
        }
      }
    }

    store[tableName] = _InMemoryTable(
      name: tableName,
      primaryKey: pk,
      autoIncrement: autoInc,
    );
    return QueryResult();
  }

  static QueryResult _execDropTable(
    Map<String, _InMemoryTable> store,
    String sql,
  ) {
    final match = RegExp(
      r'^DROP\s+TABLE\s+(?:IF\s+EXISTS\s+)?([^\s;]+)\s*;?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (match == null) {
      throw DatabaseException(
        message: 'Invalid DROP TABLE syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }
    final tableName = _stripQuotes(match.group(1)!);
    final ifExists = RegExp(r'IF\s+EXISTS', caseSensitive: false).hasMatch(sql);
    if (!store.containsKey(tableName) && !ifExists) {
      throw DatabaseException(
        message: 'Table "$tableName" does not exist.',
        code: 'TABLE_NOT_FOUND',
      );
    }
    store.remove(tableName);
    return QueryResult();
  }

  static QueryResult _execInsert(
    Map<String, _InMemoryTable> store,
    SqlDialect dialect,
    String sql,
    List<Object?> parameters,
  ) {
    final match = RegExp(
      r'^INSERT\s+INTO\s+([^\s(]+)\s*\(([^)]+)\)\s*VALUES\s*(.+?)(?:\s+RETURNING\s+(.+))?$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (match == null) {
      throw DatabaseException(
        message: 'Invalid INSERT syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final tableName = _stripQuotes(match.group(1)!);
    final table = _requireTable(store, tableName);
    final columns =
        _splitTopLevelComma(match.group(2)!).map(_stripQuotes).toList();
    final valuesPart = match.group(3)!.trim();
    final returningCols = match.group(4);

    final rowGroups = _splitInsertTuples(valuesPart);
    var sequentialParamIndex = 0;
    final insertedRows = <Map<String, dynamic>>[];
    Object? lastInsertId;

    for (final tuple in rowGroups) {
      final rawExprs = _splitTopLevelComma(tuple);
      if (rawExprs.length != columns.length) {
        throw DatabaseException(
          message: 'INSERT column count does not match value count.',
          code: 'SQL_SYNTAX_ERROR',
        );
      }

      final row = <String, dynamic>{};
      for (var i = 0; i < columns.length; i++) {
        final (val, consumed) = _evalTokenValue(
          rawExprs[i].trim(),
          parameters,
          sequentialParamIndex,
        );
        sequentialParamIndex += consumed;
        row[columns[i]] = val;
      }

      final pk = table.primaryKey;
      if (pk != null) {
        if (!row.containsKey(pk) || row[pk] == null) {
          if (table.autoIncrement) {
            row[pk] = table.allocateId();
          }
        } else if (row[pk] is int) {
          final provided = row[pk] as int;
          if (provided >= table._nextId) {
            table._nextId = provided + 1;
          }
        }
        lastInsertId = row[pk];
      }

      table.rows.add(row);
      insertedRows.add(
        returningCols == null
            ? Map<String, dynamic>.of(row)
            : _projectRow(row, returningCols),
      );
    }

    return QueryResult(
      rows:
          returningCols != null ? insertedRows : const <Map<String, dynamic>>[],
      affectedRows: insertedRows.length,
      insertId: lastInsertId,
    );
  }

  static QueryResult _execSelect(
    Map<String, _InMemoryTable> store,
    SqlDialect dialect,
    String sql,
    List<Object?> parameters,
  ) {
    final pingMatch = RegExp(
      r'^SELECT\s+1(?:\s+AS\s+([^\s;]+))?\s*;?$',
      caseSensitive: false,
    ).firstMatch(sql);
    if (pingMatch != null) {
      final colName = _stripQuotes(pingMatch.group(1) ?? 'ok');
      return QueryResult(
        rows: <Map<String, dynamic>>[
          <String, dynamic>{colName: 1},
        ],
      );
    }

    final selectMatch = RegExp(
      r'^SELECT\s+(DISTINCT\s+)?(.+?)\s+FROM\s+([^\s]+)(?:\s+AS\s+([^\s]+))?(.*)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (selectMatch == null) {
      throw DatabaseException(
        message: 'Invalid SELECT syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final isDistinct = selectMatch.group(1) != null;
    final projection = selectMatch.group(2)!.trim();
    final tableName = _stripQuotes(selectMatch.group(3)!);
    final table = _requireTable(store, tableName);
    var remainder = selectMatch.group(5)!.trim();

    final paramCursor = _ParamCursor(parameters);

    // Optional JOINs.
    var workingRows = table.rows
        .map((Map<String, dynamic> r) => Map<String, dynamic>.of(r))
        .toList();

    final joinRegex = RegExp(
      r'^(INNER\s+JOIN|LEFT\s+JOIN|RIGHT\s+JOIN)\s+([^\s]+)(?:\s+AS\s+([^\s]+))?\s+ON\s+([^\s=]+)\s*=\s*([^\s]+)(.*)$',
      caseSensitive: false,
      dotAll: true,
    );
    while (true) {
      final jm = joinRegex.firstMatch(remainder);
      if (jm == null) {
        break;
      }
      final joinType = jm.group(1)!.toUpperCase();
      final joinTable = _requireTable(store, _stripQuotes(jm.group(2)!));
      final leftCol = _stripQualifiedCol(jm.group(4)!);
      final rightCol = _stripQualifiedCol(jm.group(5)!);
      remainder = jm.group(6)!.trim();

      final joined = <Map<String, dynamic>>[];
      for (final leftRow in workingRows) {
        var matchedAny = false;
        for (final rightRow in joinTable.rows) {
          if (leftRow[leftCol] == rightRow[rightCol]) {
            matchedAny = true;
            joined.add(<String, dynamic>{...rightRow, ...leftRow});
          }
        }
        if (!matchedAny && joinType.startsWith('LEFT')) {
          joined.add(leftRow);
        }
      }
      workingRows = joined;
    }

    // Extract optional WHERE, ORDER BY, LIMIT, OFFSET.
    final clauseSections = _splitSelectTail(remainder);

    if (clauseSections.whereClause != null) {
      final predicate = _parseWherePredicate(
        clauseSections.whereClause!,
        paramCursor,
      );
      workingRows = workingRows.where(predicate).toList();
    }

    // Aggregate COUNT(*).
    final countMatch = RegExp(
      r'^COUNT\(\*\)(?:\s+AS\s+([^\s]+))?$',
      caseSensitive: false,
    ).firstMatch(projection);
    if (countMatch != null) {
      final alias = countMatch.group(1) == null
          ? 'count'
          : _stripQuotes(countMatch.group(1)!);
      return QueryResult(
        rows: <Map<String, dynamic>>[
          <String, dynamic>{alias: workingRows.length},
        ],
      );
    }

    if (clauseSections.orderByClause != null) {
      final orderTerms = _splitTopLevelComma(clauseSections.orderByClause!);
      workingRows.sort((Map<String, dynamic> a, Map<String, dynamic> b) {
        for (final term in orderTerms) {
          final tokens = term.trim().split(RegExp(r'\s+'));
          final col = _stripQualifiedCol(tokens.first);
          final desc = tokens.length > 1 && tokens.last.toUpperCase() == 'DESC';
          final cmp = _compareDynamic(a[col], b[col]);
          if (cmp != 0) {
            return desc ? -cmp : cmp;
          }
        }
        return 0;
      });
    }

    var projected = workingRows
        .map((Map<String, dynamic> r) => _projectRow(r, projection))
        .toList();

    if (isDistinct) {
      final seen = <String>{};
      projected = projected.where((Map<String, dynamic> row) {
        final key = row.entries.map((e) => '${e.key}=${e.value}').join('|');
        return seen.add(key);
      }).toList();
    }

    var offsetVal = 0;
    int? limitVal;

    if (clauseSections.limitExpr != null) {
      final (v, _) = _evalTokenValue(
        clauseSections.limitExpr!,
        parameters,
        paramCursor.index,
      );
      if (clauseSections.limitExpr == '?') {
        paramCursor.index++;
      }
      final parsed = v as int;
      if (parsed >= 0) {
        limitVal = parsed;
      }
    }

    if (clauseSections.offsetExpr != null) {
      final (v, _) = _evalTokenValue(
        clauseSections.offsetExpr!,
        parameters,
        paramCursor.index,
      );
      if (clauseSections.offsetExpr == '?') {
        paramCursor.index++;
      }
      offsetVal = v as int;
    }

    if (offsetVal > 0) {
      projected = offsetVal >= projected.length
          ? <Map<String, dynamic>>[]
          : projected.sublist(offsetVal);
    }
    if (limitVal != null && limitVal < projected.length) {
      projected = projected.sublist(0, limitVal);
    }

    return QueryResult(rows: projected);
  }

  static QueryResult _execUpdate(
    Map<String, _InMemoryTable> store,
    SqlDialect dialect,
    String sql,
    List<Object?> parameters,
  ) {
    final match = RegExp(
      r'^UPDATE\s+([^\s]+)\s+SET\s+(.+?)(?:\s+WHERE\s+(.+?))?(?:\s+RETURNING\s+(.+))?$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (match == null) {
      throw DatabaseException(
        message: 'Invalid UPDATE syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final table = _requireTable(store, _stripQuotes(match.group(1)!));
    final setAssignments = _splitTopLevelComma(match.group(2)!);
    final whereSql = match.group(3);
    final returningCols = match.group(4);

    final cursor = _ParamCursor(parameters);
    final updates = <String, Object?>{};
    for (final assign in setAssignments) {
      final eqIndex = assign.indexOf('=');
      final col = _stripQuotes(assign.substring(0, eqIndex).trim());
      final expr = assign.substring(eqIndex + 1).trim();
      final (val, consumed) = _evalTokenValue(expr, parameters, cursor.index);
      cursor.index += consumed;
      updates[col] = val;
    }

    final predicate = whereSql == null
        ? (Map<String, dynamic> _) => true
        : _parseWherePredicate(whereSql, cursor);

    final updatedRows = <Map<String, dynamic>>[];
    var updatedCount = 0;
    for (final row in table.rows) {
      if (predicate(row)) {
        row.addAll(updates);
        updatedCount++;
        if (returningCols != null) {
          updatedRows.add(_projectRow(row, returningCols));
        }
      }
    }

    return QueryResult(
      rows: updatedRows,
      affectedRows: updatedCount,
    );
  }

  static QueryResult _execDelete(
    Map<String, _InMemoryTable> store,
    SqlDialect dialect,
    String sql,
    List<Object?> parameters,
  ) {
    final match = RegExp(
      r'^DELETE\s+FROM\s+([^\s]+)(?:\s+WHERE\s+(.+?))?(?:\s+RETURNING\s+(.+))?$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(sql);
    if (match == null) {
      throw DatabaseException(
        message: 'Invalid DELETE syntax: "$sql".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final table = _requireTable(store, _stripQuotes(match.group(1)!));
    final whereSql = match.group(2);
    final returningCols = match.group(3);

    final cursor = _ParamCursor(parameters);
    final predicate = whereSql == null
        ? (Map<String, dynamic> _) => true
        : _parseWherePredicate(whereSql, cursor);

    final deletedRows = <Map<String, dynamic>>[];
    var deletedCount = 0;
    table.rows.removeWhere((Map<String, dynamic> row) {
      if (predicate(row)) {
        deletedCount++;
        if (returningCols != null) {
          deletedRows.add(_projectRow(row, returningCols));
        }
        return true;
      }
      return false;
    });

    return QueryResult(
      rows: deletedRows,
      affectedRows: deletedCount,
    );
  }

  static _InMemoryTable _requireTable(
    Map<String, _InMemoryTable> store,
    String tableName,
  ) {
    final table = store[tableName];
    if (table == null) {
      throw DatabaseException(
        message: 'Table "$tableName" does not exist.',
        code: 'TABLE_NOT_FOUND',
      );
    }
    return table;
  }

  static Map<String, dynamic> _projectRow(
    Map<String, dynamic> row,
    String projection,
  ) {
    if (projection.trim() == '*') {
      return Map<String, dynamic>.of(row);
    }
    final cols = _splitTopLevelComma(projection);
    final out = <String, dynamic>{};
    for (final rawCol in cols) {
      final aliasMatch = RegExp(
        r'^(.+?)\s+AS\s+([^\s]+)$',
        caseSensitive: false,
      ).firstMatch(rawCol.trim());
      if (aliasMatch != null) {
        final src = _stripQualifiedCol(aliasMatch.group(1)!);
        final dst = _stripQuotes(aliasMatch.group(2)!);
        out[dst] = row[src];
      } else {
        final clean = rawCol.trim();
        if (clean.endsWith('.*') || clean == '*') {
          out.addAll(row);
        } else {
          final colName = _stripQualifiedCol(clean);
          out[colName] = row[colName];
        }
      }
    }
    return out;
  }

  static bool Function(Map<String, dynamic>) _parseWherePredicate(
    String whereSql,
    _ParamCursor cursor,
  ) {
    final trimmed = _stripOuterParens(whereSql.trim());
    if (trimmed == '1 = 1') {
      return (_) => true;
    }
    if (trimmed == '1 = 0') {
      return (_) => false;
    }

    final orParts = _splitTopLevelKeyword(trimmed, 'OR');
    if (orParts.length > 1) {
      final predicates =
          orParts.map((String p) => _parseWherePredicate(p, cursor)).toList();
      return (Map<String, dynamic> row) =>
          predicates.any((bool Function(Map<String, dynamic>) fn) => fn(row));
    }

    final andParts = _splitTopLevelKeyword(trimmed, 'AND');
    if (andParts.length > 1) {
      final predicates =
          andParts.map((String p) => _parseWherePredicate(p, cursor)).toList();
      return (Map<String, dynamic> row) =>
          predicates.every((bool Function(Map<String, dynamic>) fn) => fn(row));
    }

    final isNullMatch = RegExp(
      r'^([^\s]+)\s+IS\s+(NOT\s+)?NULL$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (isNullMatch != null) {
      final col = _stripQualifiedCol(isNullMatch.group(1)!);
      final negate = isNullMatch.group(2) != null;
      return (Map<String, dynamic> row) =>
          negate ? row[col] != null : row[col] == null;
    }

    final inMatch = RegExp(
      r'^([^\s]+)\s+IN\s*\((.+)\)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(trimmed);
    if (inMatch != null) {
      final col = _stripQualifiedCol(inMatch.group(1)!);
      final items = _splitTopLevelComma(inMatch.group(2)!).map((String token) {
        final (val, consumed) =
            _evalTokenValue(token.trim(), cursor.params, cursor.index);
        cursor.index += consumed;
        return val;
      }).toSet();
      return (Map<String, dynamic> row) => items.contains(row[col]);
    }

    final cmpMatch = RegExp(
      r'^([^\s]+)\s*(=|!=|>=|<=|>|<|LIKE)\s*(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(trimmed);
    if (cmpMatch == null) {
      throw DatabaseException(
        message: 'Unsupported WHERE clause "$trimmed".',
        code: 'SQL_SYNTAX_ERROR',
      );
    }

    final col = _stripQualifiedCol(cmpMatch.group(1)!);
    final op = cmpMatch.group(2)!.toUpperCase();
    final (expected, consumed) = _evalTokenValue(
      cmpMatch.group(3)!.trim(),
      cursor.params,
      cursor.index,
    );
    cursor.index += consumed;

    return (Map<String, dynamic> row) {
      final actual = row[col];
      switch (op) {
        case '=':
          return actual == expected;
        case '!=':
          return actual != expected;
        case '>':
          return actual != null &&
              expected != null &&
              _compareDynamic(actual, expected) > 0;
        case '>=':
          return actual != null &&
              expected != null &&
              _compareDynamic(actual, expected) >= 0;
        case '<':
          return actual != null &&
              expected != null &&
              _compareDynamic(actual, expected) < 0;
        case '<=':
          return actual != null &&
              expected != null &&
              _compareDynamic(actual, expected) <= 0;
        case 'LIKE':
          if (actual is! String || expected is! String) {
            return false;
          }
          final escaped = RegExp.escape(expected)
              .replaceAll('%', '.*')
              .replaceAll('_', '.');
          return RegExp('^$escaped\$', caseSensitive: false).hasMatch(actual);
        default:
          return false;
      }
    };
  }

  static ({
    String? whereClause,
    String? orderByClause,
    String? limitExpr,
    String? offsetExpr,
  }) _splitSelectTail(String remainder) {
    var rest = remainder.trim();
    String? offsetExpr;
    String? limitExpr;
    String? orderByClause;
    String? whereClause;

    final offsetMatch = RegExp(
      r'^(?:(.*?)\s+)?OFFSET\s+([^\s]+)\s*$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(rest);
    if (offsetMatch != null) {
      rest = (offsetMatch.group(1) ?? '').trim();
      offsetExpr = offsetMatch.group(2)!.trim();
    }

    final limitMatch = RegExp(
      r'^(?:(.*?)\s+)?LIMIT\s+([^\s]+)\s*$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(rest);
    if (limitMatch != null) {
      rest = (limitMatch.group(1) ?? '').trim();
      limitExpr = limitMatch.group(2)!.trim();
    }

    final orderMatch = RegExp(
      r'^(?:(.*?)\s+)?ORDER\s+BY\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(rest);
    if (orderMatch != null) {
      rest = (orderMatch.group(1) ?? '').trim();
      orderByClause = orderMatch.group(2)!.trim();
    }

    final whereMatch = RegExp(
      r'^(?:.*?\s+)?WHERE\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(rest);
    if (whereMatch != null) {
      whereClause = whereMatch.group(1)!.trim();
    }

    return (
      whereClause: whereClause,
      orderByClause: orderByClause,
      limitExpr: limitExpr,
      offsetExpr: offsetExpr,
    );
  }

  static (Object?, int) _evalTokenValue(
    String token,
    List<Object?> params,
    int sequentialIndex,
  ) {
    if (token == '?') {
      return (params[sequentialIndex], 1);
    }
    if (token.startsWith(r'$')) {
      final idx = int.tryParse(token.substring(1));
      if (idx != null && idx >= 1 && idx <= params.length) {
        return (params[idx - 1], 0);
      }
    }
    if (token.toUpperCase() == 'NULL') {
      return (null, 0);
    }
    if (token.toUpperCase() == 'TRUE') {
      return (true, 0);
    }
    if (token.toUpperCase() == 'FALSE') {
      return (false, 0);
    }
    if (token.startsWith("'") && token.endsWith("'") && token.length >= 2) {
      return (token.substring(1, token.length - 1), 0);
    }
    final intVal = int.tryParse(token);
    if (intVal != null) {
      return (intVal, 0);
    }
    final doubleVal = double.tryParse(token);
    if (doubleVal != null) {
      return (doubleVal, 0);
    }
    return (token, 0);
  }

  static int _compareDynamic(Object? a, Object? b) {
    if (a == null && b == null) {
      return 0;
    }
    if (a == null) {
      return -1;
    }
    if (b == null) {
      return 1;
    }
    if (a is num && b is num) {
      return a.compareTo(b);
    }
    if (a is DateTime && b is DateTime) {
      return a.compareTo(b);
    }
    return a.toString().compareTo(b.toString());
  }

  static String _stripQuotes(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length >= 2) {
      final first = trimmed[0];
      final last = trimmed[trimmed.length - 1];
      if ((first == '"' && last == '"') || (first == '`' && last == '`')) {
        return trimmed.substring(1, trimmed.length - 1);
      }
    }
    return trimmed;
  }

  static String _stripQualifiedCol(String raw) {
    final dot = raw.lastIndexOf('.');
    if (dot >= 0) {
      return _stripQuotes(raw.substring(dot + 1));
    }
    return _stripQuotes(raw);
  }

  static String _stripOuterParens(String input) {
    var s = input;
    while (s.startsWith('(') && s.endsWith(')')) {
      var depth = 0;
      var wrapsWhole = true;
      for (var i = 0; i < s.length; i++) {
        if (s[i] == '(') {
          depth++;
        } else if (s[i] == ')') {
          depth--;
          if (depth == 0 && i < s.length - 1) {
            wrapsWhole = false;
            break;
          }
        }
      }
      if (!wrapsWhole) {
        break;
      }
      s = s.substring(1, s.length - 1).trim();
    }
    return s;
  }

  static List<String> _splitInsertTuples(String valuesPart) {
    final tuples = <String>[];
    var depth = 0;
    var start = -1;
    var inQuote = false;
    for (var i = 0; i < valuesPart.length; i++) {
      final ch = valuesPart[i];
      if (ch == "'") {
        inQuote = !inQuote;
        continue;
      }
      if (inQuote) {
        continue;
      }
      if (ch == '(') {
        if (depth == 0) {
          start = i + 1;
        }
        depth++;
      } else if (ch == ')') {
        depth--;
        if (depth == 0 && start >= 0) {
          tuples.add(valuesPart.substring(start, i));
          start = -1;
        }
      }
    }
    return tuples;
  }

  static List<String> _splitTopLevelComma(String input) {
    final parts = <String>[];
    var start = 0;
    var depth = 0;
    var inQuote = false;
    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (ch == "'") {
        inQuote = !inQuote;
        continue;
      }
      if (inQuote) {
        continue;
      }
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
      } else if (ch == ',' && depth == 0) {
        parts.add(input.substring(start, i).trim());
        start = i + 1;
      }
    }
    parts.add(input.substring(start).trim());
    return parts;
  }

  static List<String> _splitTopLevelKeyword(String input, String keyword) {
    final parts = <String>[];
    var start = 0;
    var depth = 0;
    var inQuote = false;
    final upper = input.toUpperCase();
    final kwLen = keyword.length;

    for (var i = 0; i <= input.length - kwLen; i++) {
      final ch = input[i];
      if (ch == "'") {
        inQuote = !inQuote;
        continue;
      }
      if (inQuote) {
        continue;
      }
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
      } else if (depth == 0 && upper.startsWith(keyword, i)) {
        final beforeOk = i == 0 || input[i - 1] == ' ' || input[i - 1] == ')';
        final afterIdx = i + kwLen;
        final afterOk = afterIdx >= input.length ||
            input[afterIdx] == ' ' ||
            input[afterIdx] == '(';
        if (beforeOk && afterOk) {
          parts.add(input.substring(start, i).trim());
          start = afterIdx;
          i = afterIdx - 1;
        }
      }
    }
    parts.add(input.substring(start).trim());
    return parts;
  }
}

final class _ParamCursor {
  _ParamCursor(this.params);

  final List<Object?> params;
  int index = 0;
}
