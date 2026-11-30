import 'driver.dart';
import 'query_builder.dart';

const String _pivotKeyAlias = '_zest_pivot_key';

/// Batch `belongs-to` relation descriptor (`Parent.foreignKey -> Child.ownerKey`)
/// preventing N+1 queries via single-query `WHERE ... IN (...)` loading.
class BelongsToRelation<Parent, Child, Key> {
  /// Creates a [BelongsToRelation] descriptor.
  const BelongsToRelation({
    required this.table,
    this.ownerKeyColumn = 'id',
    required this.getForeignKey,
    required this.getOwnerKey,
    required this.fromRow,
    this.defaultWhere,
    this.softDeleteColumn,
  });

  /// Target owner/parent table name (e.g. `'users'`).
  final String table;

  /// Key column in [table] matched against parent foreign keys (defaults `'id'`).
  final String ownerKeyColumn;

  /// Extracts the foreign key from a [Parent] instance (`null` entries skipped).
  final Key? Function(Parent parent) getForeignKey;

  /// Extracts the primary/owner key from a fetched [Child] instance.
  final Key Function(Child child) getOwnerKey;

  /// Row-to-entity mapper for [Child].
  final Child Function(Map<String, dynamic> row) fromRow;

  /// Optional baseline filter applied when loading related rows.
  final WhereClause? defaultWhere;

  /// Optional soft-delete column (e.g. `'deleted_at'`) excluded automatically
  /// unless `includeDeleted: true` is passed when loading.
  final String? softDeleteColumn;

  /// Loads related [Child] records in a single batch query indexed by [Key].
  Future<Map<Key, Child>> loadByKey(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) {
    return loadBelongsTo<Parent, Child, Key>(
      pool: pool,
      parents: parents,
      table: table,
      ownerKeyColumn: ownerKeyColumn,
      getForeignKey: getForeignKey,
      getOwnerKey: getOwnerKey,
      fromRow: fromRow,
      where: _mergeWhere(defaultWhere, where),
      softDeleteColumn: includeDeleted ? null : softDeleteColumn,
      executor: executor,
    );
  }

  /// Loads related [Child] records mapped per [Parent] instance.
  Future<Map<Parent, Child?>> load(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final byKey = await loadByKey(
      pool,
      parentList,
      where: where,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    return <Parent, Child?>{
      for (final parent in parentList)
        parent: _lookupChild(byKey, getForeignKey(parent)),
    };
  }

  /// Batch-loads related [Child] entities and attaches them to each [Parent]
  /// via [assign].
  Future<void> loadAndAttach(
    SqlPool pool,
    Iterable<Parent> parents,
    void Function(Parent parent, Child? related) assign, {
    WhereClause? where,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final byKey = await loadByKey(
      pool,
      parentList,
      where: where,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    for (final parent in parentList) {
      assign(parent, _lookupChild(byKey, getForeignKey(parent)));
    }
  }

  static Child? _lookupChild<Child, Key>(Map<Key, Child> byKey, Key? fk) {
    if (fk == null) {
      return null;
    }
    return byKey[fk];
  }
}

/// Batch `has-many` relation descriptor (`Parent.key -> Child.foreignKey`)
/// preventing N+1 queries via single-query `WHERE ... IN (...)` loading.
class HasManyRelation<Parent, Child, Key> {
  /// Creates a [HasManyRelation] descriptor.
  const HasManyRelation({
    required this.table,
    required this.foreignKeyColumn,
    required this.getParentKey,
    required this.getChildForeignKey,
    required this.fromRow,
    this.orderBy,
    this.descending = false,
    this.defaultWhere,
    this.softDeleteColumn,
  });

  /// Child table name (e.g. `'posts'`).
  final String table;

  /// Foreign key column on [table] referencing parent IDs (e.g. `'author_id'`).
  final String foreignKeyColumn;

  /// Extracts the primary key from a [Parent] instance.
  final Key? Function(Parent parent) getParentKey;

  /// Extracts the matching foreign key from a fetched [Child] instance.
  final Key Function(Child child) getChildForeignKey;

  /// Row-to-entity mapper for [Child].
  final Child Function(Map<String, dynamic> row) fromRow;

  /// Default `ORDER BY` column applied when loading children.
  final String? orderBy;

  /// Default sort direction for [orderBy].
  final bool descending;

  /// Optional baseline filter applied when loading children.
  final WhereClause? defaultWhere;

  /// Optional soft-delete column (e.g. `'deleted_at'`) excluded automatically
  /// unless `includeDeleted: true` is passed when loading.
  final String? softDeleteColumn;

  /// Loads related [Child] lists in a single batch query grouped by parent
  /// [Key]. Parents with zero children map to an empty list.
  Future<Map<Key, List<Child>>> loadByKey(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) {
    return loadHasMany<Parent, Child, Key>(
      pool: pool,
      parents: parents,
      table: table,
      foreignKeyColumn: foreignKeyColumn,
      getParentKey: getParentKey,
      getChildForeignKey: getChildForeignKey,
      fromRow: fromRow,
      where: _mergeWhere(defaultWhere, where),
      orderBy: orderBy ?? this.orderBy,
      descending: descending ?? this.descending,
      softDeleteColumn: includeDeleted ? null : softDeleteColumn,
      executor: executor,
    );
  }

  /// Loads related [Child] lists mapped per [Parent] instance.
  Future<Map<Parent, List<Child>>> load(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final grouped = await loadByKey(
      pool,
      parentList,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    return <Parent, List<Child>>{
      for (final parent in parentList)
        parent: _lookupList(grouped, getParentKey(parent)),
    };
  }

  /// Batch-loads related [Child] lists and attaches them via [assign].
  Future<void> loadAndAttach(
    SqlPool pool,
    Iterable<Parent> parents,
    void Function(Parent parent, List<Child> related) assign, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final grouped = await loadByKey(
      pool,
      parentList,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    for (final parent in parentList) {
      assign(parent, _lookupList(grouped, getParentKey(parent)));
    }
  }
}

/// Batch `many-to-many` relation descriptor connecting [Parent] and [Child]
/// through a join [pivotTable] via a single joined `IN (...)` query.
class ManyToManyRelation<Parent, Child, PivotKey> {
  /// Creates a [ManyToManyRelation] descriptor.
  const ManyToManyRelation({
    required this.table,
    required this.pivotTable,
    required this.pivotParentColumn,
    required this.pivotChildColumn,
    this.childKeyColumn = 'id',
    required this.getParentKey,
    required this.fromRow,
    this.orderBy,
    this.descending = false,
    this.defaultWhere,
    this.softDeleteColumn,
  });

  /// Target related child table (e.g. `'tags'`).
  final String table;

  /// Join/pivot table linking parents and children (e.g. `'post_tags'`).
  final String pivotTable;

  /// Column in [pivotTable] referencing [Parent] keys (e.g. `'post_id'`).
  final String pivotParentColumn;

  /// Column in [pivotTable] referencing [Child] keys (e.g. `'tag_id'`).
  final String pivotChildColumn;

  /// Target primary key column on [table] matching [pivotChildColumn].
  final String childKeyColumn;

  /// Extracts the join key from a [Parent] instance.
  final PivotKey? Function(Parent parent) getParentKey;

  /// Row-to-entity mapper for [Child].
  final Child Function(Map<String, dynamic> row) fromRow;

  /// Optional default `ORDER BY` column applied when loading related items.
  final String? orderBy;

  /// Default sort direction for [orderBy].
  final bool descending;

  /// Optional baseline filter applied when loading related rows.
  final WhereClause? defaultWhere;

  /// Optional soft-delete column on [table] excluded unless `includeDeleted`.
  final String? softDeleteColumn;

  /// Loads related [Child] lists in a single joined batch query grouped by
  /// parent [PivotKey].
  Future<Map<PivotKey, List<Child>>> loadByKey(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) {
    return loadManyToMany<Parent, Child, PivotKey>(
      pool: pool,
      parents: parents,
      table: table,
      pivotTable: pivotTable,
      pivotParentColumn: pivotParentColumn,
      pivotChildColumn: pivotChildColumn,
      childKeyColumn: childKeyColumn,
      getParentKey: getParentKey,
      fromRow: fromRow,
      where: _mergeWhere(defaultWhere, where),
      orderBy: orderBy ?? this.orderBy,
      descending: descending ?? this.descending,
      softDeleteColumn: includeDeleted ? null : softDeleteColumn,
      executor: executor,
    );
  }

  /// Loads related [Child] lists mapped per [Parent] instance.
  Future<Map<Parent, List<Child>>> load(
    SqlPool pool,
    Iterable<Parent> parents, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final grouped = await loadByKey(
      pool,
      parentList,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    return <Parent, List<Child>>{
      for (final parent in parentList)
        parent: _lookupList(grouped, getParentKey(parent)),
    };
  }

  /// Batch-loads related [Child] lists and attaches them via [assign].
  Future<void> loadAndAttach(
    SqlPool pool,
    Iterable<Parent> parents,
    void Function(Parent parent, List<Child> related) assign, {
    WhereClause? where,
    String? orderBy,
    bool? descending,
    bool includeDeleted = false,
    SqlConnection? executor,
  }) async {
    final parentList = parents.toList(growable: false);
    final grouped = await loadByKey(
      pool,
      parentList,
      where: where,
      orderBy: orderBy,
      descending: descending,
      includeDeleted: includeDeleted,
      executor: executor,
    );
    for (final parent in parentList) {
      assign(parent, _lookupList(grouped, getParentKey(parent)));
    }
  }
}

/// Batch-loads parent/owner records referenced by [parents]' foreign keys in a
/// single `WHERE ownerKeyColumn IN (...)` query (avoiding N+1 queries).
Future<Map<Key, Child>> loadBelongsTo<Parent, Child, Key>({
  required SqlPool pool,
  required Iterable<Parent> parents,
  required String table,
  String ownerKeyColumn = 'id',
  required Key? Function(Parent parent) getForeignKey,
  required Key Function(Child child) getOwnerKey,
  required Child Function(Map<String, dynamic> row) fromRow,
  WhereClause? where,
  String? softDeleteColumn,
  SqlConnection? executor,
}) async {
  final keys = _collectUniqueKeys(parents, getForeignKey);
  if (keys.isEmpty) {
    return const <Never, Never>{};
  }

  final builder = from(table).whereIn(ownerKeyColumn, keys);
  _applyOptionalFilters(
    builder,
    where: where,
    softDeleteColumn: softDeleteColumn,
    softDeleteTable: table,
  );

  final result = await _runCompiled(
    pool,
    builder.compile(executor?.dialect ?? pool.dialect),
    executor,
  );

  final resolved = <Key, Child>{};
  for (final row in result.rows) {
    final entity = fromRow(row);
    resolved[getOwnerKey(entity)] = entity;
  }
  return Map<Key, Child>.unmodifiable(resolved);
}

/// Batch-loads one-to-many child records for all [parents] in a single
/// `WHERE foreignKeyColumn IN (...)` query, returning an empty list for any
/// parent key with zero matching children.
Future<Map<Key, List<Child>>> loadHasMany<Parent, Child, Key>({
  required SqlPool pool,
  required Iterable<Parent> parents,
  required String table,
  required String foreignKeyColumn,
  required Key? Function(Parent parent) getParentKey,
  required Key Function(Child child) getChildForeignKey,
  required Child Function(Map<String, dynamic> row) fromRow,
  WhereClause? where,
  String? orderBy,
  bool descending = false,
  String? softDeleteColumn,
  SqlConnection? executor,
}) async {
  final keys = _collectUniqueKeys(parents, getParentKey);
  if (keys.isEmpty) {
    return const <Never, List<Never>>{};
  }

  final buckets = <Key, List<Child>>{
    for (final key in keys) key: <Child>[],
  };

  final builder = from(table).whereIn(foreignKeyColumn, keys);
  _applyOptionalFilters(
    builder,
    where: where,
    softDeleteColumn: softDeleteColumn,
    softDeleteTable: table,
  );
  if (orderBy != null) {
    builder.orderBy(orderBy, descending: descending);
  }

  final result = await _runCompiled(
    pool,
    builder.compile(executor?.dialect ?? pool.dialect),
    executor,
  );

  for (final row in result.rows) {
    final entity = fromRow(row);
    final fk = getChildForeignKey(entity);
    buckets[fk]?.add(entity);
  }

  return Map<Key, List<Child>>.unmodifiable(
    buckets.map(
      (Key k, List<Child> list) =>
          MapEntry<Key, List<Child>>(k, List<Child>.unmodifiable(list)),
    ),
  );
}

/// Batch-loads many-to-many related records for all [parents] through
/// [pivotTable] in a single joined `WHERE pivotParentColumn IN (...)` query.
Future<Map<PivotKey, List<Child>>> loadManyToMany<Parent, Child, PivotKey>({
  required SqlPool pool,
  required Iterable<Parent> parents,
  required String table,
  required String pivotTable,
  required String pivotParentColumn,
  required String pivotChildColumn,
  String childKeyColumn = 'id',
  required PivotKey? Function(Parent parent) getParentKey,
  required Child Function(Map<String, dynamic> row) fromRow,
  WhereClause? where,
  String? orderBy,
  bool descending = false,
  String? softDeleteColumn,
  SqlConnection? executor,
}) async {
  final keys = _collectUniqueKeys(parents, getParentKey);
  if (keys.isEmpty) {
    return const <Never, List<Never>>{};
  }

  final buckets = <PivotKey, List<Child>>{
    for (final key in keys) key: <Child>[],
  };

  final builder = from(table)
      .select(<String>[
        '$table.*',
        '$pivotTable.$pivotParentColumn AS $_pivotKeyAlias',
      ])
      .innerJoin(
        pivotTable,
        '$table.$childKeyColumn',
        '$pivotTable.$pivotChildColumn',
      )
      .whereIn('$pivotTable.$pivotParentColumn', keys);

  _applyOptionalFilters(
    builder,
    where: where,
    softDeleteColumn: softDeleteColumn,
    softDeleteTable: table,
  );

  if (orderBy != null) {
    final qualifiedOrder = orderBy.contains('.') ? orderBy : '$table.$orderBy';
    builder.orderBy(qualifiedOrder, descending: descending);
  }

  final result = await _runCompiled(
    pool,
    builder.compile(executor?.dialect ?? pool.dialect),
    executor,
  );

  for (final row in result.rows) {
    final pivotKey = row[_pivotKeyAlias];
    if (pivotKey is! PivotKey) {
      continue;
    }
    final cleanedRow = Map<String, dynamic>.of(row)..remove(_pivotKeyAlias);
    buckets[pivotKey]?.add(fromRow(cleanedRow));
  }

  return Map<PivotKey, List<Child>>.unmodifiable(
    buckets.map(
      (PivotKey k, List<Child> list) =>
          MapEntry<PivotKey, List<Child>>(k, List<Child>.unmodifiable(list)),
    ),
  );
}

List<Key> _collectUniqueKeys<Parent, Key>(
  Iterable<Parent> parents,
  Key? Function(Parent parent) keySelector,
) {
  final unique = <Key>{};
  for (final parent in parents) {
    final key = keySelector(parent);
    if (key != null) {
      unique.add(key);
    }
  }
  return unique.toList(growable: false);
}

List<Child> _lookupList<Child, Key>(
  Map<Key, List<Child>> grouped,
  Key? key,
) {
  if (key == null) {
    return const <Never>[];
  }
  return grouped[key] ?? const <Never>[];
}

WhereClause? _mergeWhere(WhereClause? a, WhereClause? b) {
  if (a == null) {
    return b;
  }
  if (b == null) {
    return a;
  }
  return WhereClause.and(<WhereClause>[a, b]);
}

void _applyOptionalFilters(
  SelectQuery query, {
  required WhereClause? where,
  required String? softDeleteColumn,
  required String softDeleteTable,
}) {
  if (softDeleteColumn != null && softDeleteColumn.trim().isNotEmpty) {
    query.whereNull('$softDeleteTable.$softDeleteColumn');
  }
  if (where != null) {
    query.whereClause(where);
  }
}

Future<QueryResult> _runCompiled(
  SqlPool pool,
  CompiledQuery query,
  SqlConnection? executor,
) {
  return executor != null
      ? executor.queryCompiled(query)
      : pool.queryCompiled(query);
}
