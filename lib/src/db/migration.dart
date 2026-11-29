import 'package:meta/meta.dart';

import 'dialect.dart';
import 'driver.dart';
import 'query_builder.dart';

/// Versioned database schema/data migration contract.
abstract interface class Migration {
  /// Monotonically ordered migration ID (e.g., `'20261129_01_create_users'`).
  String get id;

  /// Human-readable summary of this migration.
  String get description;

  /// Applies the forward migration steps using [conn].
  Future<void> up(SqlConnection conn);

  /// Reverts the changes applied by [up] using [conn].
  Future<void> down(SqlConnection conn);
}

/// Snapshot of a registered migration's applied state.
@immutable
class MigrationStatus {
  /// Creates a [MigrationStatus].
  const MigrationStatus({
    required this.id,
    required this.description,
    required this.applied,
    this.appliedAt,
  });

  /// Migration identifier.
  final String id;

  /// Migration description.
  final String description;

  /// Whether this migration has been applied to the database.
  final bool applied;

  /// UTC timestamp when the migration was applied, or `null` if pending.
  final DateTime? appliedAt;
}

/// Transactional, version-tracked database migration runner storing applied
/// history in [tableName] (defaults to `'zest_migrations'`).
class MigrationRunner {
  /// Creates a [MigrationRunner] for [pool] and [migrations].
  MigrationRunner({
    required this.pool,
    required List<Migration> migrations,
    this.tableName = 'zest_migrations',
  }) : _migrations = _sortAndValidate(migrations);

  /// Target database pool.
  final SqlPool pool;

  /// Tracking table name (defaults to `'zest_migrations'`).
  final String tableName;

  final List<Migration> _migrations;

  /// Registered migrations sorted chronologically by [Migration.id].
  List<Migration> get migrations => List<Migration>.unmodifiable(_migrations);

  static List<Migration> _sortAndValidate(List<Migration> raw) {
    final seen = <String>{};
    for (final m in raw) {
      if (m.id.trim().isEmpty) {
        throw DatabaseException(
          message: 'Migration id cannot be empty.',
          code: 'INVALID_MIGRATION',
        );
      }
      if (!seen.add(m.id)) {
        throw DatabaseException(
          message: 'Duplicate migration id "${m.id}".',
          code: 'DUPLICATE_MIGRATION_ID',
        );
      }
    }
    return List<Migration>.of(raw)
      ..sort((Migration a, Migration b) => a.id.compareTo(b.id));
  }

  /// Ensures the [tableName] tracking table exists in the target database.
  Future<void> ensureTrackingTable() async {
    final d = pool.dialect;
    final qTable = d.quoteIdentifier(tableName);
    final qId = d.quoteIdentifier('id');
    final qDesc = d.quoteIdentifier('description');
    final qAppliedAt = d.quoteIdentifier('applied_at');

    await pool.execute(
      'CREATE TABLE IF NOT EXISTS $qTable ('
      '$qId VARCHAR(255) PRIMARY KEY, '
      '$qDesc TEXT NOT NULL, '
      '$qAppliedAt TEXT NOT NULL'
      ')',
    );
  }

  /// Returns the current [MigrationStatus] for every registered migration.
  Future<List<MigrationStatus>> status() async {
    await ensureTrackingTable();
    final appliedRows = await _fetchAppliedRows();
    final appliedById = <String, DateTime?>{
      for (final row in appliedRows)
        row['id'] as String: row['applied_at'] == null
            ? null
            : DateTime.tryParse(row['applied_at'] as String),
    };

    return _migrations.map((Migration m) {
      final applied = appliedById.containsKey(m.id);
      return MigrationStatus(
        id: m.id,
        description: m.description,
        applied: applied,
        appliedAt: appliedById[m.id],
      );
    }).toList(growable: false);
  }

  /// Applies all pending migrations in ascending [Migration.id] order, each
  /// wrapped inside its own database transaction.
  ///
  /// Returns the list of newly applied migration IDs.
  Future<List<String>> migrateUp() async {
    await ensureTrackingTable();
    final appliedRows = await _fetchAppliedRows();
    final appliedIds =
        appliedRows.map((Map<String, dynamic> r) => r['id'] as String).toSet();

    final appliedNow = <String>[];
    for (final migration in _migrations) {
      if (appliedIds.contains(migration.id)) {
        continue;
      }

      await pool.runInTransaction((SqlTransaction tx) async {
        await migration.up(tx);
        final insert = insertInto(tableName).values(<String, Object?>{
          'id': migration.id,
          'description': migration.description,
          'applied_at': DateTime.now().toUtc().toIso8601String(),
        }).compile(tx.dialect);
        await tx.queryCompiled(insert);
      });

      appliedNow.add(migration.id);
    }

    return appliedNow;
  }

  /// Rolls back the most recently applied [steps] migrations by running
  /// `down()` and removing their tracking records inside transactions.
  ///
  /// Returns the list of rolled-back migration IDs in rollback order.
  Future<List<String>> rollback({int steps = 1}) async {
    RangeError.checkValueInInterval(steps, 1, 1 << 30, 'steps');
    await ensureTrackingTable();

    final appliedQuery = from(tableName)
        .select(const <String>['id'])
        .orderBy('id', descending: true)
        .limit(steps)
        .compile(pool.dialect);
    final appliedRows = (await pool.queryCompiled(appliedQuery)).rows;

    final byId = <String, Migration>{
      for (final m in _migrations) m.id: m,
    };

    final rolledBack = <String>[];
    for (final row in appliedRows) {
      final id = row['id'] as String;
      final migration = byId[id];
      if (migration == null) {
        throw DatabaseException(
          message: 'Cannot rollback applied migration "$id": '
              'migration definition not found.',
          code: 'MISSING_MIGRATION_DEFINITION',
        );
      }

      await pool.runInTransaction((SqlTransaction tx) async {
        await migration.down(tx);
        final del = deleteFrom(tableName).where('id', id).compile(tx.dialect);
        await tx.queryCompiled(del);
      });

      rolledBack.add(id);
    }

    return rolledBack;
  }

  /// Alias for [rollback].
  Future<List<String>> migrateDown({int steps = 1}) => rollback(steps: steps);

  Future<List<Map<String, dynamic>>> _fetchAppliedRows() async {
    final query = from(tableName)
        .select(const <String>['id', 'description', 'applied_at'])
        .orderBy('id')
        .compile(pool.dialect);
    return (await pool.queryCompiled(query)).rows;
  }
}
