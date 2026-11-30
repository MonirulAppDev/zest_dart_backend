import 'package:meta/meta.dart';

import 'dialect.dart';

/// Compiled parameterized SQL query ready for execution.
@immutable
class CompiledQuery {
  /// Creates a [CompiledQuery].
  CompiledQuery(
    this.sql, [
    List<Object?> parameters = const <Object?>[],
  ]) : parameters = List<Object?>.unmodifiable(parameters);

  /// Parameterized SQL string.
  final String sql;

  /// Bound positional parameter values matching placeholders in [sql].
  final List<Object?> parameters;

  @override
  String toString() => 'CompiledQuery($sql, params: $parameters)';
}

/// Supported SQL comparison operators.
enum WhereOperator {
  equals('='),
  notEquals('!='),
  greaterThan('>'),
  greaterThanOrEqual('>='),
  lessThan('<'),
  lessThanOrEqual('<='),
  like('LIKE');

  const WhereOperator(this.sql);

  /// SQL operator token.
  final String sql;
}

/// Supported SQL JOIN types.
enum JoinType {
  inner('INNER JOIN'),
  left('LEFT JOIN'),
  right('RIGHT JOIN');

  const JoinType(this.sql);

  /// SQL join clause keyword.
  final String sql;
}

/// Composable, SQL-injection-safe `WHERE` AST node.
sealed class WhereClause {
  const WhereClause();

  /// `column = value` (or `column IS NULL` when [value] is `null`).
  factory WhereClause.equals(String column, Object? value) {
    if (value == null) {
      return WhereClause.isNull(column);
    }
    return _ComparisonWhere(column, WhereOperator.equals, value);
  }

  /// `column != value` (or `column IS NOT NULL` when [value] is `null`).
  factory WhereClause.notEquals(String column, Object? value) {
    if (value == null) {
      return WhereClause.isNotNull(column);
    }
    return _ComparisonWhere(column, WhereOperator.notEquals, value);
  }

  /// `column > value`.
  const factory WhereClause.gt(String column, Object value) =
      _ComparisonWhere.gt;

  /// `column >= value`.
  const factory WhereClause.gte(String column, Object value) =
      _ComparisonWhere.gte;

  /// `column < value`.
  const factory WhereClause.lt(String column, Object value) =
      _ComparisonWhere.lt;

  /// `column <= value`.
  const factory WhereClause.lte(String column, Object value) =
      _ComparisonWhere.lte;

  /// `column LIKE pattern`.
  const factory WhereClause.like(String column, String pattern) =
      _ComparisonWhere.like;

  /// `column IN (values...)` (compiles to `1 = 0` when [values] is empty).
  factory WhereClause.inList(String column, Iterable<Object?> values) {
    return _InListWhere(column, values.toList(growable: false));
  }

  /// `column IS NULL`.
  const factory WhereClause.isNull(String column) = _NullWhere.isNull;

  /// `column IS NOT NULL`.
  const factory WhereClause.isNotNull(String column) = _NullWhere.isNotNull;

  /// Combines [clauses] with `AND`.
  factory WhereClause.and(List<WhereClause> clauses) =>
      _CompositeWhere('AND', List<WhereClause>.unmodifiable(clauses));

  /// Combines [clauses] with `OR`.
  factory WhereClause.or(List<WhereClause> clauses) =>
      _CompositeWhere('OR', List<WhereClause>.unmodifiable(clauses));

  /// Compiles this clause against [dialect], appending placeholders and pushing
  /// values into [params].
  String compile(SqlDialect dialect, List<Object?> params);
}

final class _ComparisonWhere extends WhereClause {
  const _ComparisonWhere(this.column, this.operator, this.value);

  const _ComparisonWhere.gt(this.column, Object this.value)
      : operator = WhereOperator.greaterThan;

  const _ComparisonWhere.gte(this.column, Object this.value)
      : operator = WhereOperator.greaterThanOrEqual;

  const _ComparisonWhere.lt(this.column, Object this.value)
      : operator = WhereOperator.lessThan;

  const _ComparisonWhere.lte(this.column, Object this.value)
      : operator = WhereOperator.lessThanOrEqual;

  const _ComparisonWhere.like(this.column, String this.value)
      : operator = WhereOperator.like;

  final String column;
  final WhereOperator operator;
  final Object? value;

  @override
  String compile(SqlDialect dialect, List<Object?> params) {
    final quoted = dialect.quoteIdentifier(column);
    params.add(value);
    return '$quoted ${operator.sql} ${dialect.placeholder(params.length)}';
  }
}

final class _NullWhere extends WhereClause {
  const _NullWhere.isNull(this.column) : isNullCheck = true;
  const _NullWhere.isNotNull(this.column) : isNullCheck = false;

  final String column;
  final bool isNullCheck;

  @override
  String compile(SqlDialect dialect, List<Object?> params) {
    final quoted = dialect.quoteIdentifier(column);
    return isNullCheck ? '$quoted IS NULL' : '$quoted IS NOT NULL';
  }
}

final class _InListWhere extends WhereClause {
  const _InListWhere(this.column, this.values);

  final String column;
  final List<Object?> values;

  @override
  String compile(SqlDialect dialect, List<Object?> params) {
    if (values.isEmpty) {
      return '1 = 0';
    }
    final quoted = dialect.quoteIdentifier(column);
    final placeholders = <String>[];
    for (final value in values) {
      params.add(value);
      placeholders.add(dialect.placeholder(params.length));
    }
    return '$quoted IN (${placeholders.join(', ')})';
  }
}

final class _CompositeWhere extends WhereClause {
  const _CompositeWhere(this.logicalOp, this.clauses);

  final String logicalOp;
  final List<WhereClause> clauses;

  @override
  String compile(SqlDialect dialect, List<Object?> params) {
    if (clauses.isEmpty) {
      return logicalOp == 'AND' ? '1 = 1' : '1 = 0';
    }
    if (clauses.length == 1) {
      return clauses.first.compile(dialect, params);
    }
    final parts = clauses
        .map((WhereClause c) => c.compile(dialect, params))
        .join(' $logicalOp ');
    return '($parts)';
  }
}

/// Shared `WHERE` clause builder methods used by [SelectQuery], [UpdateQuery],
/// and [DeleteQuery].
abstract mixin class _WhereBuilder<T extends _WhereBuilder<T>> {
  final List<_WhereEntry> _whereEntries = <_WhereEntry>[];

  /// Whether at least one `WHERE` predicate has been added.
  bool get hasWhereClause => _whereEntries.isNotEmpty;

  T _addWhere(String connector, WhereClause clause) {
    _whereEntries.add(_WhereEntry(connector, clause));
    return this as T;
  }

  /// Adds `AND column = value` (or `IS NULL` if [value] is `null`).
  T where(String column, Object? value) =>
      _addWhere('AND', WhereClause.equals(column, value));

  /// Adds `AND column != value` (or `IS NOT NULL` if [value] is `null`).
  T whereNot(String column, Object? value) =>
      _addWhere('AND', WhereClause.notEquals(column, value));

  /// Adds `AND column > value`.
  T whereGt(String column, Object value) =>
      _addWhere('AND', WhereClause.gt(column, value));

  /// Adds `AND column >= value`.
  T whereGte(String column, Object value) =>
      _addWhere('AND', WhereClause.gte(column, value));

  /// Adds `AND column < value`.
  T whereLt(String column, Object value) =>
      _addWhere('AND', WhereClause.lt(column, value));

  /// Adds `AND column <= value`.
  T whereLte(String column, Object value) =>
      _addWhere('AND', WhereClause.lte(column, value));

  /// Adds `AND column LIKE pattern`.
  T whereLike(String column, String pattern) =>
      _addWhere('AND', WhereClause.like(column, pattern));

  /// Adds `AND column IN (values...)`.
  T whereIn(String column, Iterable<Object?> values) =>
      _addWhere('AND', WhereClause.inList(column, values));

  /// Adds `AND column IS NULL`.
  T whereNull(String column) => _addWhere('AND', WhereClause.isNull(column));

  /// Adds `AND column IS NOT NULL`.
  T whereNotNull(String column) =>
      _addWhere('AND', WhereClause.isNotNull(column));

  /// Adds `OR column = value`.
  T orWhere(String column, Object? value) =>
      _addWhere('OR', WhereClause.equals(column, value));

  /// Appends a pre-built [WhereClause] joined with `AND` (or `OR` when
  /// [orConnector] is `true`).
  T whereClause(WhereClause clause, {bool orConnector = false}) =>
      _addWhere(orConnector ? 'OR' : 'AND', clause);

  void _appendWhereSql(
    StringBuffer buffer,
    SqlDialect dialect,
    List<Object?> params,
  ) {
    if (_whereEntries.isEmpty) {
      return;
    }
    buffer.write(' WHERE ');
    // Group consecutive AND clauses when OR appears so precedence stays natural.
    final orGroups = <List<WhereClause>>[<WhereClause>[]];
    for (var i = 0; i < _whereEntries.length; i++) {
      final entry = _whereEntries[i];
      if (i > 0 && entry.connector == 'OR') {
        orGroups.add(<WhereClause>[entry.clause]);
      } else {
        orGroups.last.add(entry.clause);
      }
    }

    if (orGroups.length == 1) {
      buffer.write(
        orGroups.first
            .map((WhereClause c) => c.compile(dialect, params))
            .join(' AND '),
      );
      return;
    }

    final orSql = orGroups.map((List<WhereClause> group) {
      if (group.length == 1) {
        return group.first.compile(dialect, params);
      }
      final inner = group
          .map((WhereClause c) => c.compile(dialect, params))
          .join(' AND ');
      return '($inner)';
    }).join(' OR ');
    buffer.write(orSql);
  }
}

final class _WhereEntry {
  const _WhereEntry(this.connector, this.clause);
  final String connector;
  final WhereClause clause;
}

final class _JoinClause {
  const _JoinClause(
    this.type,
    this.table,
    this.leftColumn,
    this.rightColumn,
    this.alias,
  );

  final JoinType type;
  final String table;
  final String leftColumn;
  final String rightColumn;
  final String? alias;
}

final class _OrderByClause {
  const _OrderByClause(this.column, this.descending);
  final String column;
  final bool descending;
}

/// Top-level helper starting a [SelectQuery] on [table].
SelectQuery from(String table, {String? alias}) =>
    SelectQuery.from(table, alias: alias);

/// Top-level helper starting an [InsertQuery] into [table].
InsertQuery insertInto(String table) => InsertQuery.into(table);

/// Top-level helper starting an [UpdateQuery] on [table].
UpdateQuery updateTable(String table) => UpdateQuery.table(table);

/// Top-level helper starting a [DeleteQuery] on [table].
DeleteQuery deleteFrom(String table) => DeleteQuery.from(table);

/// Fluent parameterized `SELECT` query builder.
class SelectQuery with _WhereBuilder<SelectQuery> {
  /// Creates a [SelectQuery] targeting [table].
  SelectQuery.from(this.table, {this.alias});

  /// Creates an independent copy of [other], optionally omitting projections,
  /// `ORDER BY`, or `LIMIT`/`OFFSET` clauses (used by pagination helpers).
  SelectQuery.copyFrom(
    SelectQuery other, {
    bool includeProjections = true,
    bool includeOrderBy = true,
    bool includeLimitOffset = true,
  })  : table = other.table,
        alias = other.alias,
        _distinct = other._distinct {
    if (includeProjections) {
      _columns.addAll(other._columns);
      _rawExpressions.addAll(other._rawExpressions);
    }
    _joins.addAll(other._joins);
    _whereEntries.addAll(other._whereEntries);
    if (includeOrderBy) {
      _orderBys.addAll(other._orderBys);
    }
    _groupBys.addAll(other._groupBys);
    if (includeLimitOffset) {
      _limit = other._limit;
      _offset = other._offset;
    }
  }

  /// Target table name.
  final String table;

  /// Optional table alias.
  final String? alias;

  /// Returns `true` if at least one `ORDER BY` clause has been added.
  bool get hasOrderBy => _orderBys.isNotEmpty;

  /// Returns an exact mutable clone of this query.
  SelectQuery clone() => SelectQuery.copyFrom(this);

  final List<String> _columns = <String>[];
  final List<String> _rawExpressions = <String>[];
  final List<_JoinClause> _joins = <_JoinClause>[];
  final List<_OrderByClause> _orderBys = <_OrderByClause>[];
  final List<String> _groupBys = <String>[];
  bool _distinct = false;
  int? _limit;
  int? _offset;

  /// Selects specific [columns] (defaults to `*` if omitted).
  SelectQuery select(List<String> columns) {
    _columns
      ..clear()
      ..addAll(columns);
    return this;
  }

  /// Adds an aggregate `COUNT(*)` projection (for internal repository use or
  /// explicit count queries).
  SelectQuery selectCount({String alias = 'count'}) {
    _columns.clear();
    _rawExpressions.clear();
    _rawExpressions.add('COUNT(*) AS $alias');
    return this;
  }

  /// Marks the query as `SELECT DISTINCT`.
  SelectQuery distinct([bool value = true]) {
    _distinct = value;
    return this;
  }

  /// Adds a `JOIN` clause matching [leftColumn] = [rightColumn].
  SelectQuery join(
    String table,
    String leftColumn,
    String rightColumn, {
    JoinType type = JoinType.inner,
    String? alias,
  }) {
    _joins.add(_JoinClause(type, table, leftColumn, rightColumn, alias));
    return this;
  }

  /// Adds an `INNER JOIN` clause.
  SelectQuery innerJoin(
    String table,
    String leftColumn,
    String rightColumn, {
    String? alias,
  }) =>
      join(table, leftColumn, rightColumn, type: JoinType.inner, alias: alias);

  /// Adds a `LEFT JOIN` clause.
  SelectQuery leftJoin(
    String table,
    String leftColumn,
    String rightColumn, {
    String? alias,
  }) =>
      join(table, leftColumn, rightColumn, type: JoinType.left, alias: alias);

  /// Adds an `ORDER BY` clause.
  SelectQuery orderBy(String column, {bool descending = false}) {
    _orderBys.add(_OrderByClause(column, descending));
    return this;
  }

  /// Adds `GROUP BY` columns.
  SelectQuery groupBy(List<String> columns) {
    _groupBys.addAll(columns);
    return this;
  }

  /// Sets the maximum number of rows returned.
  SelectQuery limit(int count) {
    RangeError.checkNotNegative(count, 'count');
    _limit = count;
    return this;
  }

  /// Sets the row offset.
  SelectQuery offset(int count) {
    RangeError.checkNotNegative(count, 'count');
    _offset = count;
    return this;
  }

  /// Compiles this `SELECT` statement into a parameterized [CompiledQuery].
  CompiledQuery compile(SqlDialect dialect) {
    final params = <Object?>[];
    final buffer = StringBuffer('SELECT ');
    if (_distinct) {
      buffer.write('DISTINCT ');
    }

    if (_rawExpressions.isNotEmpty) {
      // Only allow validated COUNT(*) AS <ident> expressions.
      for (final expr in _rawExpressions) {
        final match =
            RegExp(r'^COUNT\(\*\)\s+AS\s+([A-Za-z_]\w*)$').firstMatch(expr);
        if (match == null) {
          throw DatabaseException(
            message: 'Unsupported raw projection "$expr".',
            code: 'INVALID_SQL_PROJECTION',
          );
        }
        buffer.write(
          'COUNT(*) AS ${dialect.quoteIdentifier(match.group(1)!)}',
        );
      }
    } else if (_columns.isEmpty) {
      buffer.write('*');
    } else {
      buffer.write(_columns.map(dialect.quoteIdentifier).join(', '));
    }

    buffer.write(' FROM ${dialect.quoteIdentifier(table)}');
    if (alias != null) {
      buffer.write(' AS ${dialect.quoteIdentifier(alias!)}');
    }

    for (final join in _joins) {
      buffer.write(
        ' ${join.type.sql} ${dialect.quoteIdentifier(join.table)}',
      );
      if (join.alias != null) {
        buffer.write(' AS ${dialect.quoteIdentifier(join.alias!)}');
      }
      buffer.write(
        ' ON ${dialect.quoteIdentifier(join.leftColumn)} = '
        '${dialect.quoteIdentifier(join.rightColumn)}',
      );
    }

    _appendWhereSql(buffer, dialect, params);

    if (_groupBys.isNotEmpty) {
      buffer.write(
        ' GROUP BY ${_groupBys.map(dialect.quoteIdentifier).join(', ')}',
      );
    }

    if (_orderBys.isNotEmpty) {
      final orderSql = _orderBys
          .map(
            (_OrderByClause o) => '${dialect.quoteIdentifier(o.column)} '
                '${o.descending ? 'DESC' : 'ASC'}',
          )
          .join(', ');
      buffer.write(' ORDER BY $orderSql');
    }

    dialect.appendLimitOffset(buffer, params, limit: _limit, offset: _offset);
    return CompiledQuery(buffer.toString(), params);
  }
}

/// Fluent parameterized `INSERT` query builder.
class InsertQuery {
  /// Creates an [InsertQuery] targeting [table].
  InsertQuery.into(this.table);

  /// Target table name.
  final String table;

  final List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  List<String>? _returningColumns;

  /// Adds a single row of column values to insert.
  InsertQuery values(Map<String, Object?> row) {
    _rows.add(row);
    return this;
  }

  /// Adds multiple rows for batch insertion.
  InsertQuery valuesList(List<Map<String, Object?>> rows) {
    _rows.addAll(rows);
    return this;
  }

  /// Requests `RETURNING` columns when supported by the [SqlDialect].
  InsertQuery returning([List<String> columns = const <String>['*']]) {
    _returningColumns = columns;
    return this;
  }

  /// Compiles this `INSERT` statement into a parameterized [CompiledQuery].
  CompiledQuery compile(SqlDialect dialect) {
    if (_rows.isEmpty || _rows.first.isEmpty) {
      throw DatabaseException(
        message: 'InsertQuery requires at least one non-empty row.',
        code: 'EMPTY_INSERT_VALUES',
      );
    }

    final columns = _rows.first.keys.toList(growable: false);
    final quotedCols = columns.map(dialect.quoteIdentifier).join(', ');
    final params = <Object?>[];

    final rowGroups = <String>[];
    for (final row in _rows) {
      if (row.length != columns.length) {
        throw DatabaseException(
          message: 'All batch insert rows must contain identical columns.',
          code: 'INCONSISTENT_INSERT_ROW',
        );
      }
      final placeholders = <String>[];
      for (final col in columns) {
        if (!row.containsKey(col)) {
          throw DatabaseException(
            message: 'Missing column "$col" in batch insert row.',
            code: 'INCONSISTENT_INSERT_ROW',
          );
        }
        params.add(row[col]);
        placeholders.add(dialect.placeholder(params.length));
      }
      rowGroups.add('(${placeholders.join(', ')})');
    }

    final buffer = StringBuffer(
      'INSERT INTO ${dialect.quoteIdentifier(table)} ($quotedCols) '
      'VALUES ${rowGroups.join(', ')}',
    );

    if (_returningColumns != null &&
        _returningColumns!.isNotEmpty &&
        dialect.supportsReturning) {
      buffer.write(
        ' RETURNING ${_returningColumns!.map(dialect.quoteIdentifier).join(', ')}',
      );
    }

    return CompiledQuery(buffer.toString(), params);
  }
}

/// Fluent parameterized `UPDATE` query builder with full-table mutation guard.
class UpdateQuery with _WhereBuilder<UpdateQuery> {
  /// Creates an [UpdateQuery] targeting [table].
  UpdateQuery.table(this.table);

  /// Target table name.
  final String table;

  final Map<String, Object?> _values = <String, Object?>{};
  List<String>? _returningColumns;

  /// Sets column-value pairs to update.
  UpdateQuery set(Map<String, Object?> values) {
    _values.addAll(values);
    return this;
  }

  /// Requests `RETURNING` columns when supported by the [SqlDialect].
  UpdateQuery returning([List<String> columns = const <String>['*']]) {
    _returningColumns = columns;
    return this;
  }

  /// Compiles this `UPDATE` statement into a parameterized [CompiledQuery].
  ///
  /// Throws [DatabaseException] if [set] has no columns or if no `WHERE` clause
  /// is present unless [allowUnsafeFullTable] is explicitly `true`.
  CompiledQuery compile(
    SqlDialect dialect, {
    bool allowUnsafeFullTable = false,
  }) {
    if (_values.isEmpty) {
      throw DatabaseException(
        message: 'UpdateQuery requires at least one column in set().',
        code: 'EMPTY_UPDATE_VALUES',
      );
    }
    if (!hasWhereClause && !allowUnsafeFullTable) {
      throw DatabaseException(
        message:
            'Refusing to compile UPDATE on "$table" without a WHERE clause. '
            'Pass allowUnsafeFullTable: true if updating all rows is intentional.',
        code: 'UNSAFE_FULL_TABLE_UPDATE',
      );
    }

    final params = <Object?>[];
    final assignments = <String>[];
    for (final entry in _values.entries) {
      params.add(entry.value);
      assignments.add(
        '${dialect.quoteIdentifier(entry.key)} = '
        '${dialect.placeholder(params.length)}',
      );
    }

    final buffer = StringBuffer(
      'UPDATE ${dialect.quoteIdentifier(table)} SET ${assignments.join(', ')}',
    );
    _appendWhereSql(buffer, dialect, params);

    if (_returningColumns != null &&
        _returningColumns!.isNotEmpty &&
        dialect.supportsReturning) {
      buffer.write(
        ' RETURNING ${_returningColumns!.map(dialect.quoteIdentifier).join(', ')}',
      );
    }

    return CompiledQuery(buffer.toString(), params);
  }
}

/// Fluent parameterized `DELETE` query builder with full-table mutation guard.
class DeleteQuery with _WhereBuilder<DeleteQuery> {
  /// Creates a [DeleteQuery] targeting [table].
  DeleteQuery.from(this.table);

  /// Target table name.
  final String table;

  List<String>? _returningColumns;

  /// Requests `RETURNING` columns when supported by the [SqlDialect].
  DeleteQuery returning([List<String> columns = const <String>['*']]) {
    _returningColumns = columns;
    return this;
  }

  /// Compiles this `DELETE` statement into a parameterized [CompiledQuery].
  ///
  /// Throws [DatabaseException] if no `WHERE` clause is present unless
  /// [allowUnsafeFullTable] is explicitly `true`.
  CompiledQuery compile(
    SqlDialect dialect, {
    bool allowUnsafeFullTable = false,
  }) {
    if (!hasWhereClause && !allowUnsafeFullTable) {
      throw DatabaseException(
        message:
            'Refusing to compile DELETE on "$table" without a WHERE clause. '
            'Pass allowUnsafeFullTable: true if deleting all rows is intentional.',
        code: 'UNSAFE_FULL_TABLE_DELETE',
      );
    }

    final params = <Object?>[];
    final buffer =
        StringBuffer('DELETE FROM ${dialect.quoteIdentifier(table)}');
    _appendWhereSql(buffer, dialect, params);

    if (_returningColumns != null &&
        _returningColumns!.isNotEmpty &&
        dialect.supportsReturning) {
      buffer.write(
        ' RETURNING ${_returningColumns!.map(dialect.quoteIdentifier).join(', ')}',
      );
    }

    return CompiledQuery(buffer.toString(), params);
  }
}
