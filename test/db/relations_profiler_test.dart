import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _Author implements ZestEntity<int> {
  const _Author({this.id, required this.name});

  factory _Author.fromRow(Map<String, dynamic> row) => _Author(
        id: (row['id'] as num?)?.toInt(),
        name: row['name'] as String,
      );

  @override
  final int? id;
  final String name;
}

class _Post implements ZestEntity<int> {
  _Post({
    this.id,
    required this.authorId,
    required this.title,
    this.deletedAt,
  });

  factory _Post.fromRow(Map<String, dynamic> row) => _Post(
        id: (row['id'] as num?)?.toInt(),
        authorId: (row['author_id'] as num?)?.toInt(),
        title: row['title'] as String,
        deletedAt: parseDbTimestamp(row['deleted_at']),
      );

  @override
  final int? id;
  final int? authorId;
  final String title;
  final DateTime? deletedAt;

  _Author? author;
  List<_Tag> tags = const <_Tag>[];
}

class _Tag implements ZestEntity<int> {
  const _Tag({this.id, required this.label});

  factory _Tag.fromRow(Map<String, dynamic> row) => _Tag(
        id: (row['id'] as num?)?.toInt(),
        label: row['label'] as String,
      );

  @override
  final int? id;
  final String label;
}

void main() {
  group('Batch Relation Loading & QueryProfiler', () {
    late InMemorySqlDriver rawPool;
    late QueryProfiler profiler;
    late ProfiledSqlPool pool;
    late List<QueryLogEntry> capturedLogs;
    late List<(String, int)> nPlusOneHints;

    setUp(() async {
      rawPool = InMemorySqlDriver(dialect: const PostgresDialect());
      capturedLogs = <QueryLogEntry>[];
      nPlusOneHints = <(String, int)>[];
      profiler = QueryProfiler(
        slowQueryThreshold: const Duration(milliseconds: 50),
        nPlusOneThreshold: 3,
        onQuery: capturedLogs.add,
        onPotentialNPlusOne: (String pattern, int count) {
          nPlusOneHints.add((pattern, count));
        },
      );
      pool = rawPool.withProfiler(profiler);

      await rawPool.execute(
        'CREATE TABLE "authors" (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)',
      );
      await rawPool.execute(
        'CREATE TABLE "posts" (id INTEGER PRIMARY KEY AUTOINCREMENT, author_id INTEGER, title TEXT NOT NULL, deleted_at TEXT)',
      );
      await rawPool.execute(
        'CREATE TABLE "tags" (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL)',
      );
      await rawPool.execute(
        'CREATE TABLE "post_tags" (post_id INTEGER NOT NULL, tag_id INTEGER NOT NULL)',
      );

      await rawPool.execute(
        'INSERT INTO "authors" (name) VALUES (\$1), (\$2), (\$3)',
        <Object?>['Alice', 'Bob', 'Charlie'],
      );
      await rawPool.execute(
        'INSERT INTO "posts" (author_id, title, deleted_at) VALUES '
        '(\$1, \$2, NULL), (\$3, \$4, NULL), (\$5, \$6, NULL), (\$7, \$8, \$9)',
        <Object?>[
          1,
          'Dart 3 Tips',
          1,
          'Zest v2 Routing',
          2,
          'Null Author Excluded Next',
          1,
          'Deleted Draft',
          '2026-11-30T10:00:00Z',
        ],
      );
      await rawPool.execute(
        'INSERT INTO "posts" (author_id, title, deleted_at) VALUES (NULL, \$1, NULL)',
        <Object?>['Orphan Post'],
      );
      await rawPool.execute(
        'INSERT INTO "tags" (label) VALUES (\$1), (\$2), (\$3)',
        <Object?>['dart', 'backend', 'orm'],
      );
      await rawPool.execute(
        'INSERT INTO "post_tags" (post_id, tag_id) VALUES '
        '(1, 1), (1, 2), (2, 1), (2, 3), (3, 2)',
      );
    });

    tearDown(() => rawPool.close());

    test(
        'loadBelongsTo, loadHasMany, and loadManyToMany each execute a single batch IN query',
        () async {
      final postRows = await pool.queryCompiled(
        from('posts')
            .whereNull('deleted_at')
            .orderBy('id')
            .compile(pool.dialect),
      );
      final posts = postRows.rows.map(_Post.fromRow).toList();
      expect(posts, hasLength(4)); // posts 1, 2, 3, 5

      final authorRows = await pool.queryCompiled(
        from('authors').orderBy('id').compile(pool.dialect),
      );
      final authors = authorRows.rows.map(_Author.fromRow).toList();

      profiler.clear();

      // 1. BelongsTo batch query + attachment.
      final belongsTo = BelongsToRelation<_Post, _Author, int>(
        table: 'authors',
        getForeignKey: (_Post p) => p.authorId,
        getOwnerKey: (_Author a) => a.id!,
        fromRow: _Author.fromRow,
      );
      await belongsTo.loadAndAttach(
        pool,
        posts,
        (_Post post, _Author? author) => post.author = author,
      );

      expect(profiler.totalQueries, 1);
      expect(profiler.entries.single.sql, contains('IN (\$1, \$2)'));
      expect(posts[0].author?.name, 'Alice');
      expect(posts[1].author?.name, 'Alice');
      expect(posts[2].author?.name, 'Bob');
      expect(posts[3].author, isNull); // Orphan post had null authorId.

      // 2. HasMany batch query (excludes soft-deleted post #4).
      profiler.clear();
      final postsByAuthor = await loadHasMany<_Author, _Post, int>(
        pool: pool,
        parents: authors,
        table: 'posts',
        foreignKeyColumn: 'author_id',
        getParentKey: (_Author a) => a.id,
        getChildForeignKey: (_Post p) => p.authorId!,
        fromRow: _Post.fromRow,
        orderBy: 'id',
        softDeleteColumn: 'deleted_at',
      );

      expect(profiler.totalQueries, 1);
      expect(postsByAuthor[1]!.map((_Post p) => p.title), <String>[
        'Dart 3 Tips',
        'Zest v2 Routing',
      ]);
      expect(postsByAuthor[2]!.map((_Post p) => p.title), <String>[
        'Null Author Excluded Next',
      ]);
      // Author 3 (Charlie) has zero posts -> guaranteed empty list.
      expect(postsByAuthor[3], isEmpty);

      // 3. ManyToMany single joined batch query + attach.
      profiler.clear();
      final tagsRelation = ManyToManyRelation<_Post, _Tag, int>(
        table: 'tags',
        pivotTable: 'post_tags',
        pivotParentColumn: 'post_id',
        pivotChildColumn: 'tag_id',
        getParentKey: (_Post p) => p.id,
        fromRow: _Tag.fromRow,
        orderBy: 'id',
      );
      await tagsRelation.loadAndAttach(
        pool,
        posts,
        (_Post p, List<_Tag> tags) => p.tags = tags,
      );

      expect(profiler.totalQueries, 1);
      expect(profiler.entries.single.sql, contains('INNER JOIN "post_tags"'));
      expect(
          posts[0].tags.map((_Tag t) => t.label), <String>['dart', 'backend']);
      expect(posts[1].tags.map((_Tag t) => t.label), <String>['dart', 'orm']);
      expect(posts[2].tags.map((_Tag t) => t.label), <String>['backend']);
      expect(posts[3].tags, isEmpty);
      expect(nPlusOneHints, isEmpty);
    });

    test('QueryProfiler detects N+1 query loops and slow queries', () async {
      // Simulate naive N+1 SELECT loop.
      for (var id = 1; id <= 3; id++) {
        await pool.queryCompiled(
          from('authors').where('id', id).compile(pool.dialect),
        );
      }
      expect(profiler.totalQueries, 3);
      expect(nPlusOneHints, hasLength(1));
      expect(nPlusOneHints.single.$2, 3);
      expect(nPlusOneHints.single.$1,
          contains('SELECT * FROM "AUTHORS" WHERE "ID" = ?'));

      // Slow query threshold trigger.
      final slowEntries = <QueryLogEntry>[];
      final slowProfiler = QueryProfiler(
        slowQueryThreshold: const Duration(milliseconds: 5),
        onSlowQuery: slowEntries.add,
      );
      await slowProfiler.measure(
        'SELECT pg_sleep(0.02)',
        const <Object?>[],
        () async {
          await Future<void>.delayed(const Duration(milliseconds: 12));
          return QueryResult();
        },
      );
      expect(slowProfiler.slowQueries, hasLength(1));
      expect(slowEntries, hasLength(1));
      expect(slowEntries.single.toJson()['sql'], 'SELECT pg_sleep(0.02)');
    });
  });
}
