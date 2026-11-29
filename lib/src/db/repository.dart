import '../core/exceptions.dart';
import 'driver.dart';
import 'query_builder.dart';

/// Base contract for database entities managed by [ZestRepository].
abstract interface class ZestEntity<ID> {
  /// Primary key value, or `null` before insertion when DB-generated.
  ID? get id;
}

/// Type-safe CRUD repository backed by parameterized queries over a [SqlPool].
class ZestRepository<T extends ZestEntity<ID>, ID> {
  /// Creates a [ZestRepository] bound to [pool] and [table].
  const ZestRepository({
    required this.pool,
    required this.table,
    required this.primaryKey,
    required this.fromRow,
    required this.toRow,
  });

  /// SQL connection pool backing this repository.
  final SqlPool pool;

  /// Target database table name.
  final String table;

  /// Primary key column name (for example `'id'`).
  final String primaryKey;

  /// Row-to-entity mapper.
  final T Function(Map<String, dynamic> row) fromRow;

  /// Entity-to-column-map serializer.
  final Map<String, dynamic> Function(T entity) toRow;

  Future<QueryResult> _run(CompiledQuery query, SqlConnection? executor) {
    return executor != null
        ? executor.queryCompiled(query)
        : pool.queryCompiled(query);
  }

  /// Finds an entity by primary key [id], or returns `null` if absent.
  Future<T?> findById(ID id, {SqlConnection? executor}) async {
    final query = from(table)
        .where(primaryKey, id)
        .limit(1)
        .compile(executor?.dialect ?? pool.dialect);
    final result = await _run(query, executor);
    final row = result.firstOrNull;
    return row == null ? null : fromRow(row);
  }

  /// Finds the first entity matching [where], or returns `null`.
  Future<T?> findOne(WhereClause where, {SqlConnection? executor}) async {
    final query = from(table)
        .whereClause(where)
        .limit(1)
        .compile(executor?.dialect ?? pool.dialect);
    final result = await _run(query, executor);
    final row = result.firstOrNull;
    return row == null ? null : fromRow(row);
  }

  /// Returns all entities matching optional [where], [orderBy], [limit], and
  /// [offset].
  Future<List<T>> findAll({
    int? limit,
    int? offset,
    WhereClause? where,
    String? orderBy,
    bool descending = false,
    SqlConnection? executor,
  }) async {
    final builder = from(table);
    if (where != null) {
      builder.whereClause(where);
    }
    if (orderBy != null) {
      builder.orderBy(orderBy, descending: descending);
    }
    if (limit != null) {
      builder.limit(limit);
    }
    if (offset != null) {
      builder.offset(offset);
    }

    final result = await _run(
      builder.compile(executor?.dialect ?? pool.dialect),
      executor,
    );
    return result.rows.map(fromRow).toList(growable: false);
  }

  /// Inserts [entity] and returns the persisted entity (including generated
  /// primary key when applicable).
  Future<T> insert(T entity, {SqlConnection? executor}) async {
    final row = Map<String, dynamic>.of(toRow(entity));
    if (row.containsKey(primaryKey) && row[primaryKey] == null) {
      row.remove(primaryKey);
    }

    final dialect = executor?.dialect ?? pool.dialect;
    final query = insertInto(table).values(row).returning().compile(dialect);
    final result = await _run(query, executor);

    if (result.isNotEmpty) {
      return fromRow(result.rows.first);
    }

    final resolvedId = (entity.id ?? result.insertId) as ID?;
    if (resolvedId != null) {
      final fetched = await findById(resolvedId, executor: executor);
      if (fetched != null) {
        return fetched;
      }
    }
    return entity;
  }

  /// Updates the row identified by [id] using values from [entity].
  ///
  /// Throws [NotFoundException] (`404`) if no row matches [id].
  Future<T> update(ID id, T entity, {SqlConnection? executor}) async {
    final row = Map<String, dynamic>.of(toRow(entity))..remove(primaryKey);
    final dialect = executor?.dialect ?? pool.dialect;
    final query = updateTable(table)
        .set(row)
        .where(primaryKey, id)
        .returning()
        .compile(dialect);

    final result = await _run(query, executor);
    if (result.affectedRows == 0 && result.isEmpty) {
      throw NotFoundException(
        message: 'Record in "$table" with $primaryKey=$id not found.',
        code: 'ENTITY_NOT_FOUND',
      );
    }
    if (result.isNotEmpty) {
      return fromRow(result.rows.first);
    }
    return (await findById(id, executor: executor)) ?? entity;
  }

  /// Deletes the row identified by [id] and returns the number of affected
  /// rows (`0` or `1`).
  Future<int> deleteById(ID id, {SqlConnection? executor}) async {
    final dialect = executor?.dialect ?? pool.dialect;
    final query = deleteFrom(table).where(primaryKey, id).compile(dialect);
    final result = await _run(query, executor);
    return result.affectedRows;
  }

  /// Counts rows in [table] matching optional [where].
  Future<int> count({WhereClause? where, SqlConnection? executor}) async {
    final builder = from(table).selectCount();
    if (where != null) {
      builder.whereClause(where);
    }
    final result = await _run(
      builder.compile(executor?.dialect ?? pool.dialect),
      executor,
    );
    return (result.firstOrNull?['count'] as num?)?.toInt() ?? 0;
  }

  /// Executes [action] inside a database transaction managed by [pool].
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  ) {
    return pool.runInTransaction<R>(action);
  }
}
