import '../core/exceptions.dart';
import 'driver.dart';
import 'query_builder.dart';
import 'soft_delete_and_timestamps.dart';

/// Base contract for database entities managed by [ZestRepository].
abstract interface class ZestEntity<ID> {
  /// Primary key value, or `null` before insertion when DB-generated.
  ID? get id;
}

/// Type-safe CRUD repository backed by parameterized queries over a [SqlPool],
/// with opt-in automatic timestamps (`created_at`/`updated_at`), soft deletes
/// (`deleted_at`), offset/cursor pagination, and trashed views.
class ZestRepository<T extends ZestEntity<ID>, ID> {
  /// Creates a [ZestRepository] bound to [pool] and [table].
  const ZestRepository({
    required this.pool,
    required this.table,
    required this.primaryKey,
    required this.fromRow,
    required this.toRow,
    this.timestamps = false,
    this.softDeletes = false,
    this.createdAtColumn = 'created_at',
    this.updatedAtColumn = 'updated_at',
    this.deletedAtColumn = 'deleted_at',
    this.clock,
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

  /// Whether [insert] and [update] automatically populate [createdAtColumn]
  /// and [updatedAtColumn].
  final bool timestamps;

  /// Whether queries exclude rows with non-null [deletedAtColumn] by default
  /// and [deleteById] performs a soft delete unless `force: true`.
  final bool softDeletes;

  /// Column name storing creation timestamps (defaults to `'created_at'`).
  final String createdAtColumn;

  /// Column name storing last-update timestamps (defaults to `'updated_at'`).
  final String updatedAtColumn;

  /// Column name storing soft-deletion timestamps (defaults to `'deleted_at'`).
  final String deletedAtColumn;

  /// Optional clock override returning current time for deterministic tests.
  final DateTime Function()? clock;

  DateTime _nowUtc() => (clock?.call() ?? DateTime.now()).toUtc();

  Future<QueryResult> _run(CompiledQuery query, SqlConnection? executor) {
    return executor != null
        ? executor.queryCompiled(query)
        : pool.queryCompiled(query);
  }

  /// Combines [base] with the appropriate soft-delete filter when [softDeletes]
  /// or [onlyDeleted] is active.
  WhereClause? applyTrashScope(
    WhereClause? base, {
    bool includeDeleted = false,
    bool onlyDeleted = false,
  }) {
    final WhereClause? trashClause;
    if (onlyDeleted) {
      trashClause = WhereClause.isNotNull(deletedAtColumn);
    } else if (softDeletes && !includeDeleted) {
      trashClause = WhereClause.isNull(deletedAtColumn);
    } else {
      trashClause = null;
    }

    if (trashClause == null) {
      return base;
    }
    if (base == null) {
      return trashClause;
    }
    return WhereClause.and(<WhereClause>[trashClause, base]);
  }

  /// Finds an entity by primary key [id], or returns `null` if absent (or
  /// soft-deleted unless [includeDeleted] or [onlyDeleted] is `true`).
  Future<T?> findById(
    ID id, {
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final effectiveWhere = applyTrashScope(
      WhereClause.equals(primaryKey, id),
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    final builder = from(table);
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
    }
    final query = builder.limit(1).compile(executor?.dialect ?? pool.dialect);
    final result = await _run(query, executor);
    final row = result.firstOrNull;
    return row == null ? null : fromRow(row);
  }

  /// Finds the first entity matching [where], or returns `null`.
  Future<T?> findOne(
    WhereClause where, {
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final effectiveWhere = applyTrashScope(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    final builder = from(table);
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
    }
    final query = builder.limit(1).compile(executor?.dialect ?? pool.dialect);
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
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final builder = from(table);
    final effectiveWhere = applyTrashScope(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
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
  /// primary key and automatic timestamps when enabled).
  Future<T> insert(T entity, {SqlConnection? executor}) async {
    final row = Map<String, dynamic>.of(toRow(entity));
    if (row.containsKey(primaryKey) && row[primaryKey] == null) {
      row.remove(primaryKey);
    }

    if (timestamps || entity is TimestampedEntity<ID>) {
      final nowIso = _nowUtc().toIso8601String();
      if (row[createdAtColumn] == null) {
        row[createdAtColumn] = nowIso;
      }
      if (row[updatedAtColumn] == null) {
        row[updatedAtColumn] = nowIso;
      }
    }

    final dialect = executor?.dialect ?? pool.dialect;
    final query = insertInto(table).values(row).returning().compile(dialect);
    final result = await _run(query, executor);

    if (result.isNotEmpty) {
      return fromRow(result.rows.first);
    }

    final resolvedId = (entity.id ?? result.insertId) as ID?;
    if (resolvedId != null) {
      final fetched = await findById(
        resolvedId,
        includeDeleted: true,
        executor: executor,
      );
      if (fetched != null) {
        return fetched;
      }
    }
    return entity;
  }

  /// Updates the row identified by [id] using values from [entity].
  ///
  /// Automatically refreshes [updatedAtColumn] when [timestamps] is `true` (or
  /// [entity] implements [TimestampedEntity]). Throws [NotFoundException]
  /// (`404`) if no matching active row exists.
  Future<T> update(
    ID id,
    T entity, {
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final row = Map<String, dynamic>.of(toRow(entity))..remove(primaryKey);

    if (timestamps || entity is TimestampedEntity<ID>) {
      row[updatedAtColumn] = _nowUtc().toIso8601String();
      if (row.containsKey(createdAtColumn) && row[createdAtColumn] == null) {
        row.remove(createdAtColumn);
      }
    }

    final dialect = executor?.dialect ?? pool.dialect;
    final whereClause = applyTrashScope(
      WhereClause.equals(primaryKey, id),
      includeDeleted: includeDeleted,
    )!;
    final query = updateTable(table)
        .set(row)
        .whereClause(whereClause)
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
    return (await findById(
          id,
          includeDeleted: includeDeleted,
          executor: executor,
        )) ??
        entity;
  }

  /// Marks the active row identified by [id] as soft-deleted by setting
  /// [deletedAtColumn] (and [updatedAtColumn] when [timestamps] is `true`).
  Future<int> softDeleteById(ID id, {SqlConnection? executor}) async {
    final nowIso = _nowUtc().toIso8601String();
    final updates = <String, Object?>{
      deletedAtColumn: nowIso,
      if (timestamps) updatedAtColumn: nowIso,
    };
    final dialect = executor?.dialect ?? pool.dialect;
    final query = updateTable(table)
        .set(updates)
        .where(primaryKey, id)
        .whereNull(deletedAtColumn)
        .compile(dialect);
    final result = await _run(query, executor);
    return result.affectedRows;
  }

  /// Restores a previously soft-deleted row identified by [id] by clearing
  /// [deletedAtColumn] back to `NULL`.
  Future<int> restoreById(ID id, {SqlConnection? executor}) async {
    final updates = <String, Object?>{
      deletedAtColumn: null,
      if (timestamps) updatedAtColumn: _nowUtc().toIso8601String(),
    };
    final dialect = executor?.dialect ?? pool.dialect;
    final query = updateTable(table)
        .set(updates)
        .where(primaryKey, id)
        .whereNotNull(deletedAtColumn)
        .compile(dialect);
    final result = await _run(query, executor);
    return result.affectedRows;
  }

  /// Permanently removes the row identified by [id] (`DELETE FROM`), bypassing
  /// soft deletes.
  Future<int> forceDeleteById(ID id, {SqlConnection? executor}) async {
    final dialect = executor?.dialect ?? pool.dialect;
    final query = deleteFrom(table).where(primaryKey, id).compile(dialect);
    final result = await _run(query, executor);
    return result.affectedRows;
  }

  /// Deletes the row identified by [id], performing a soft delete when
  /// [softDeletes] is `true` unless [force] is `true`.
  Future<int> deleteById(
    ID id, {
    bool force = false,
    SqlConnection? executor,
  }) {
    if (softDeletes && !force) {
      return softDeleteById(id, executor: executor);
    }
    return forceDeleteById(id, executor: executor);
  }

  /// Counts rows in [table] matching optional [where].
  Future<int> count({
    WhereClause? where,
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final builder = from(table).selectCount();
    final effectiveWhere = applyTrashScope(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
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
