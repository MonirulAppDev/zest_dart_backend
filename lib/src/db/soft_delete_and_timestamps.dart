import 'driver.dart';
import 'pagination.dart';
import 'query_builder.dart';
import 'repository.dart';

/// Contract / mixin for entities tracked with creation and update timestamps.
abstract mixin class TimestampedEntity<ID> implements ZestEntity<ID> {
  /// UTC timestamp when this record was created, or `null` before insert.
  DateTime? get createdAt;

  /// UTC timestamp when this record was last updated, or `null` before insert.
  DateTime? get updatedAt;
}

/// Contract / mixin for entities supporting non-destructive soft deletes via
/// a nullable [deletedAt] timestamp column.
abstract mixin class SoftDeletableEntity<ID> implements ZestEntity<ID> {
  /// UTC timestamp when this record was soft-deleted, or `null` when active.
  DateTime? get deletedAt;

  /// Returns `true` when [deletedAt] is non-null.
  bool get isDeleted => deletedAt != null;
}

/// Parses either a [DateTime] or an ISO-8601 [String] column value returned by
/// SQL drivers into a UTC [DateTime?].
DateTime? parseDbTimestamp(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is DateTime) {
    return value.toUtc();
  }
  if (value is String && value.trim().isNotEmpty) {
    return DateTime.tryParse(value.trim())?.toUtc();
  }
  return null;
}

/// Formats [value] as a canonical UTC ISO-8601 string for database storage.
String encodeDbTimestamp(DateTime value) => value.toUtc().toIso8601String();

/// Scoped read/pagination view over a [ZestRepository] returning either
/// all rows ([withTrashed]) or exclusively soft-deleted rows ([onlyTrashed]).
class TrashedRepositoryView<T extends ZestEntity<ID>, ID> {
  const TrashedRepositoryView._(
    this._repository, {
    required this.includeDeleted,
    required this.onlyDeleted,
  });

  final ZestRepository<T, ID> _repository;

  /// Whether soft-deleted records are included alongside active records.
  final bool includeDeleted;

  /// Whether queries return exclusively soft-deleted records.
  final bool onlyDeleted;

  /// Finds a record matching [id] under this view's trash filter.
  Future<T?> findById(ID id, {SqlConnection? executor}) {
    return _repository.findById(
      id,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }

  /// Finds the first record matching [where] under this view's trash filter.
  Future<T?> findOne(WhereClause where, {SqlConnection? executor}) {
    return _repository.findOne(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }

  /// Lists records matching optional filters under this view's trash filter.
  Future<List<T>> findAll({
    int? limit,
    int? offset,
    WhereClause? where,
    String? orderBy,
    bool descending = false,
    SqlConnection? executor,
  }) {
    return _repository.findAll(
      limit: limit,
      offset: offset,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }

  /// Counts records matching optional [where] under this view's trash filter.
  Future<int> count({WhereClause? where, SqlConnection? executor}) {
    return _repository.count(
      where: where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }

  /// Returns an offset-paginated [PageResult] under this view's trash filter.
  Future<PageResult<T>> paginate({
    int page = 1,
    int perPage = 20,
    WhereClause? where,
    String? orderBy,
    bool descending = false,
    SqlConnection? executor,
  }) {
    return _repository.paginate(
      page: page,
      perPage: perPage,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }

  /// Returns a keyset-paginated [CursorPageResult] under this view's trash
  /// filter.
  Future<CursorPageResult<T>> cursorPaginate({
    required String cursorColumn,
    String? cursor,
    int limit = 20,
    bool descending = false,
    WhereClause? where,
    SqlConnection? executor,
  }) {
    return _repository.cursorPaginate(
      cursorColumn: cursorColumn,
      cursor: cursor,
      limit: limit,
      descending: descending,
      where: where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
      executor: executor,
    );
  }
}

/// Fluent soft-delete helpers on [ZestRepository].
extension ZestRepositorySoftDeleteExtension<T extends ZestEntity<ID>, ID>
    on ZestRepository<T, ID> {
  /// Scoped view returning both active and soft-deleted records.
  TrashedRepositoryView<T, ID> get withTrashed =>
      TrashedRepositoryView<T, ID>._(
        this,
        includeDeleted: true,
        onlyDeleted: false,
      );

  /// Scoped view returning exclusively soft-deleted records.
  TrashedRepositoryView<T, ID> get onlyTrashed =>
      TrashedRepositoryView<T, ID>._(
        this,
        includeDeleted: true,
        onlyDeleted: true,
      );

  /// Deletes the record identified by [id] (soft delete by default when
  /// `softDeletes` is enabled unless [force] is `true`).
  Future<int> delete(
    ID id, {
    bool force = false,
    SqlConnection? executor,
  }) {
    return deleteById(id, force: force, executor: executor);
  }

  /// Deletes [entity] by primary key (soft delete unless [force] is `true`).
  Future<int> deleteEntity(
    T entity, {
    bool force = false,
    SqlConnection? executor,
  }) {
    final id = entity.id;
    if (id == null) {
      throw ArgumentError('Cannot delete an entity without an ID.');
    }
    return deleteById(id, force: force, executor: executor);
  }

  /// Restores a previously soft-deleted record identified by [id].
  Future<int> restore(ID id, {SqlConnection? executor}) =>
      restoreById(id, executor: executor);

  /// Restores a previously soft-deleted [entity] by primary key.
  Future<int> restoreEntity(T entity, {SqlConnection? executor}) {
    final id = entity.id;
    if (id == null) {
      throw ArgumentError('Cannot restore an entity without an ID.');
    }
    return restoreById(id, executor: executor);
  }
}

/// Fluent soft-delete filter helpers for raw [SelectQuery] builders.
extension SelectQuerySoftDeleteExtension on SelectQuery {
  /// Explicitly marks a query as including soft-deleted rows (no extra
  /// `deleted_at` constraint added).
  SelectQuery withTrashed() => this;

  /// Restricts results to soft-deleted rows where [deletedAtColumn] is not null.
  SelectQuery onlyTrashed({String deletedAtColumn = 'deleted_at'}) =>
      whereNotNull(deletedAtColumn);

  /// Restricts results to non-deleted rows where [deletedAtColumn] is null.
  SelectQuery withoutTrashed({String deletedAtColumn = 'deleted_at'}) =>
      whereNull(deletedAtColumn);
}
