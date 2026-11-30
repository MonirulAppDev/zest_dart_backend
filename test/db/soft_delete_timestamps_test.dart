import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _Document with TimestampedEntity<int>, SoftDeletableEntity<int> {
  const _Document({
    this.id,
    required this.name,
    this.createdAt,
    this.updatedAt,
    this.deletedAt,
  });

  factory _Document.fromRow(Map<String, dynamic> row) {
    return _Document(
      id: (row['id'] as num?)?.toInt(),
      name: row['name'] as String,
      createdAt: parseDbTimestamp(row['created_at']),
      updatedAt: parseDbTimestamp(row['updated_at']),
      deletedAt: parseDbTimestamp(row['deleted_at']),
    );
  }

  @override
  final int? id;
  final String name;

  @override
  final DateTime? createdAt;

  @override
  final DateTime? updatedAt;

  @override
  final DateTime? deletedAt;

  _Document copyWith({String? name}) => _Document(
        id: id,
        name: name ?? this.name,
        createdAt: createdAt,
        updatedAt: updatedAt,
        deletedAt: deletedAt,
      );

  Map<String, dynamic> toRow() => <String, dynamic>{
        'id': id,
        'name': name,
        'created_at': createdAt == null ? null : encodeDbTimestamp(createdAt!),
        'updated_at': updatedAt == null ? null : encodeDbTimestamp(updatedAt!),
        'deleted_at': deletedAt == null ? null : encodeDbTimestamp(deletedAt!),
      };
}

void main() {
  group('Soft Deletes & Automatic Timestamps', () {
    late InMemorySqlDriver pool;
    late DateTime currentClock;
    late ZestRepository<_Document, int> repo;

    setUp(() async {
      pool = InMemorySqlDriver();
      await pool.execute(
        'CREATE TABLE "documents" ('
        'id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'name TEXT NOT NULL, '
        'created_at TEXT, '
        'updated_at TEXT, '
        'deleted_at TEXT'
        ')',
      );
      currentClock = DateTime.utc(2026, 11, 30, 10);
      repo = ZestRepository<_Document, int>(
        pool: pool,
        table: 'documents',
        primaryKey: 'id',
        fromRow: _Document.fromRow,
        toRow: (_Document d) => d.toRow(),
        timestamps: true,
        softDeletes: true,
        clock: () => currentClock,
      );
    });

    tearDown(() => pool.close());

    test(
        'sets created_at on insert and updates updated_at on update while preserving created_at',
        () async {
      final created = await repo.insert(const _Document(name: 'Spec v1'));
      expect(created.id, 1);
      expect(created.createdAt, DateTime.utc(2026, 11, 30, 10));
      expect(created.updatedAt, DateTime.utc(2026, 11, 30, 10));
      expect(created.isDeleted, isFalse);

      currentClock = currentClock.add(const Duration(minutes: 15));
      final updated = await repo.update(
        1,
        const _Document(id: 1, name: 'Spec v2'),
      );
      expect(updated.name, 'Spec v2');
      expect(updated.createdAt, DateTime.utc(2026, 11, 30, 10));
      expect(updated.updatedAt, DateTime.utc(2026, 11, 30, 10, 15));
    });

    test(
        'softDelete hides records by default, withTrashed/onlyTrashed inspect them, restore & forceDelete work',
        () async {
      final doc1 = await repo.insert(const _Document(name: 'Alpha'));
      final doc2 = await repo.insert(const _Document(name: 'Beta'));

      expect(await repo.count(), 2);

      // Default delete on softDeletes repository soft-deletes.
      currentClock = currentClock.add(const Duration(minutes: 5));
      expect(await repo.delete(doc1.id!), 1);

      expect(await repo.findById(doc1.id!), isNull);
      expect(
        await repo.findOne(WhereClause.equals('name', 'Alpha')),
        isNull,
      );
      expect(await repo.count(), 1);
      expect(
        (await repo.findAll()).map((_Document d) => d.name),
        <String>['Beta'],
      );

      // Soft-deleted row cannot be updated unless includeDeleted: true.
      await expectLater(
        repo.update(doc1.id!, doc1.copyWith(name: 'Alpha Updated')),
        throwsA(isA<NotFoundException>()),
      );

      // withTrashed returns both active and trashed.
      final allWithTrashed = await repo.withTrashed.findAll(orderBy: 'id');
      expect(allWithTrashed.map((_Document d) => d.name),
          <String>['Alpha', 'Beta']);
      expect(allWithTrashed.first.isDeleted, isTrue);
      expect(
        allWithTrashed.first.deletedAt,
        DateTime.utc(2026, 11, 30, 10, 5),
      );
      expect(await repo.withTrashed.count(), 2);

      // onlyTrashed returns exclusively soft-deleted records.
      final trashedOnly = await repo.onlyTrashed.findAll();
      expect(trashedOnly.map((_Document d) => d.name), <String>['Alpha']);
      expect(await repo.onlyTrashed.count(), 1);
      expect(await repo.onlyTrashed.findById(doc2.id!), isNull);

      // SelectQuery soft-delete helpers.
      final rawOnlyDeleted = await pool.queryCompiled(
        from('documents').onlyTrashed().compile(pool.dialect),
      );
      expect(rawOnlyDeleted.rows, hasLength(1));

      // Restore makes doc1 active again and advances updated_at.
      currentClock = currentClock.add(const Duration(minutes: 10));
      expect(await repo.restore(doc1.id!), 1);
      expect(await repo.restore(doc1.id!), 0); // Already active.

      final restored = await repo.findById(doc1.id!);
      expect(restored, isNotNull);
      expect(restored!.deletedAt, isNull);
      expect(restored.updatedAt, DateTime.utc(2026, 11, 30, 10, 15));
      expect(await repo.count(), 2);

      // Soft delete doc2 then forceDelete removes it permanently even in withTrashed.
      await repo.deleteEntity(doc2);
      expect(await repo.withTrashed.count(), 2);
      expect(await repo.delete(doc2.id!, force: true), 1);
      expect(await repo.withTrashed.count(), 1);
      expect(await repo.withTrashed.findById(doc2.id!), isNull);
    });
  });
}
