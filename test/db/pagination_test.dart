import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _Article with TimestampedEntity<int>, SoftDeletableEntity<int> {
  const _Article({
    this.id,
    required this.title,
    required this.category,
    this.publishedAt,
    this.createdAt,
    this.updatedAt,
    this.deletedAt,
  });

  factory _Article.fromRow(Map<String, dynamic> row) {
    return _Article(
      id: (row['id'] as num?)?.toInt(),
      title: row['title'] as String,
      category: row['category'] as String,
      publishedAt: parseDbTimestamp(row['published_at']),
      createdAt: parseDbTimestamp(row['created_at']),
      updatedAt: parseDbTimestamp(row['updated_at']),
      deletedAt: parseDbTimestamp(row['deleted_at']),
    );
  }

  @override
  final int? id;
  final String title;
  final String category;
  final DateTime? publishedAt;

  @override
  final DateTime? createdAt;

  @override
  final DateTime? updatedAt;

  @override
  final DateTime? deletedAt;

  Map<String, dynamic> toRow() => <String, dynamic>{
        'id': id,
        'title': title,
        'category': category,
        if (publishedAt != null)
          'published_at': encodeDbTimestamp(publishedAt!),
        'created_at': createdAt == null ? null : encodeDbTimestamp(createdAt!),
        'updated_at': updatedAt == null ? null : encodeDbTimestamp(updatedAt!),
        'deleted_at': deletedAt == null ? null : encodeDbTimestamp(deletedAt!),
      };
}

Future<void> _createArticlesTable(SqlPool pool) async {
  await pool.execute(
    'CREATE TABLE "articles" ('
    'id INTEGER PRIMARY KEY AUTOINCREMENT, '
    'title TEXT NOT NULL, '
    'category TEXT NOT NULL, '
    'published_at TEXT, '
    'created_at TEXT, '
    'updated_at TEXT, '
    'deleted_at TEXT'
    ')',
  );
}

void main() {
  group('Offset & Cursor Pagination', () {
    test('PageResult computes totals, page flags, map, and toJson accurately',
        () {
      final empty = PageResult<int>(
        items: const <int>[],
        page: 1,
        perPage: 10,
        totalItems: 0,
      );
      expect(empty.totalPages, 0);
      expect(empty.hasNextPage, isFalse);
      expect(empty.hasPreviousPage, isFalse);

      final page2 = PageResult<int>(
        items: const <int>[11, 12],
        page: 2,
        perPage: 5,
        totalItems: 12,
      );
      expect(page2.totalPages, 3);
      expect(page2.hasPreviousPage, isTrue);
      expect(page2.hasNextPage, isTrue);

      final mapped = page2.map((int v) => 'item-$v');
      expect(mapped.items, <String>['item-11', 'item-12']);
      final json = mapped.toJson((String s) => s);
      expect(json['pagination'], <String, dynamic>{
        'page': 2,
        'perPage': 5,
        'totalItems': 12,
        'totalPages': 3,
        'hasNextPage': true,
        'hasPreviousPage': true,
      });
    });

    for (final dialect in <SqlDialect>[
      const SqliteDialect(),
      const PostgresDialect(),
      const MySqlDialect(),
    ]) {
      test(
        'SelectQuery and ZestRepository offset + cursor pagination work on ${dialect.name}',
        () async {
          final pool = InMemorySqlDriver(dialect: dialect);
          addTearDown(pool.close);
          await _createArticlesTable(pool);

          final repo = ZestRepository<_Article, int>(
            pool: pool,
            table: 'articles',
            primaryKey: 'id',
            fromRow: _Article.fromRow,
            toRow: (_Article a) => a.toRow(),
            timestamps: true,
            softDeletes: true,
          );

          final baseTime = DateTime.utc(2026, 11, 1, 12);
          for (var i = 1; i <= 7; i++) {
            await repo.insert(
              _Article(
                title: 'Post $i',
                category: i.isOdd ? 'tech' : 'news',
                publishedAt: baseTime.add(Duration(minutes: i)),
              ),
            );
          }

          // Soft-delete post 4 so default repository pagination excludes it.
          await repo.softDeleteById(4);

          // SelectQuery direct paginate leaves original query unmutated.
          final techQuery = from('articles')
              .where('category', 'tech')
              .whereNull('deleted_at')
              .orderBy('id');

          final qPage1 = await techQuery.paginate(pool, page: 1, perPage: 2);
          expect(qPage1.totalItems, 4);
          expect(qPage1.totalPages, 2);
          expect(qPage1.hasNextPage, isTrue);
          expect(qPage1.hasPreviousPage, isFalse);
          expect(
            qPage1.items.map((Map<String, dynamic> r) => r['id']),
            <Object?>[1, 3],
          );

          final qPage2 = await techQuery.paginate(pool, page: 2, perPage: 2);
          expect(qPage2.hasNextPage, isFalse);
          expect(qPage2.hasPreviousPage, isTrue);
          expect(
            qPage2.items.map((Map<String, dynamic> r) => r['id']),
            <Object?>[5, 7],
          );

          // Repository offset paginate excludes soft-deleted #4 -> 6 active items.
          final repoPage1 = await repo.paginate(
            page: 1,
            perPage: 4,
            orderBy: 'id',
          );
          expect(repoPage1.totalItems, 6);
          expect(repoPage1.totalPages, 2);
          expect(
            repoPage1.items.map((_Article a) => a.id),
            <int?>[1, 2, 3, 5],
          );

          // Repository cursor pagination walking forward ascending.
          final c1 = await repo.cursorPaginate(
            cursorColumn: 'id',
            limit: 2,
          );
          expect(c1.hasMore, isTrue);
          expect(c1.previousCursor, isNull);
          expect(c1.nextCursor, isNotNull);
          expect(c1.items.map((_Article a) => a.id), <int?>[1, 2]);

          final c2 = await repo.cursorPaginate(
            cursorColumn: 'id',
            cursor: c1.nextCursor,
            limit: 2,
          );
          expect(c2.hasMore, isTrue);
          expect(c2.previousCursor, isNotNull);
          expect(c2.nextCursor, isNotNull);
          expect(c2.items.map((_Article a) => a.id), <int?>[3, 5]);

          final c3 = await repo.cursorPaginate(
            cursorColumn: 'id',
            cursor: c2.nextCursor,
            limit: 2,
          );
          expect(c3.hasMore, isFalse);
          expect(c3.nextCursor, isNull);
          expect(c3.previousCursor, isNotNull);
          expect(c3.items.map((_Article a) => a.id), <int?>[6, 7]);

          // Cursor pagination descending on ISO-8601 published_at column.
          final desc1 = await repo.cursorPaginate(
            cursorColumn: 'published_at',
            limit: 3,
            descending: true,
          );
          expect(desc1.hasMore, isTrue);
          expect(desc1.items.map((_Article a) => a.id), <int?>[7, 6, 5]);

          final desc2 = await repo.cursorPaginate(
            cursorColumn: 'published_at',
            cursor: desc1.nextCursor,
            limit: 3,
            descending: true,
          );
          expect(desc2.hasMore, isFalse);
          expect(desc2.items.map((_Article a) => a.id), <int?>[3, 2, 1]);
        },
      );
    }
  });
}
