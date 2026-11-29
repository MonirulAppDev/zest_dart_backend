import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('Dialect SQL compilation (PostgreSQL, MySQL, SQLite)', () {
    const pg = PostgresDialect();
    const mysql = MySqlDialect();
    const sqlite = SqliteDialect();

    test(
        'compiles SelectQuery across all 3 dialects with proper quoting and placeholders',
        () {
      final query = from('users')
          .select(<String>['id', 'email', 'role'])
          .where('active', true)
          .whereIn('role', <String>['admin', 'editor'])
          .orderBy('created_at', descending: true)
          .limit(20)
          .offset(0);

      final pgCompiled = query.compile(pg);
      expect(
        pgCompiled.sql,
        equals(
          'SELECT "id", "email", "role" FROM "users" '
          'WHERE "active" = \$1 AND "role" IN (\$2, \$3) '
          'ORDER BY "created_at" DESC LIMIT \$4 OFFSET \$5',
        ),
      );
      expect(pgCompiled.parameters,
          equals(<Object?>[true, 'admin', 'editor', 20, 0]));

      final mysqlCompiled = query.compile(mysql);
      expect(
        mysqlCompiled.sql,
        equals(
          'SELECT `id`, `email`, `role` FROM `users` '
          'WHERE `active` = ? AND `role` IN (?, ?) '
          'ORDER BY `created_at` DESC LIMIT ? OFFSET ?',
        ),
      );
      expect(
        mysqlCompiled.parameters,
        equals(<Object?>[true, 'admin', 'editor', 20, 0]),
      );

      final sqliteCompiled = query.compile(sqlite);
      expect(
        sqliteCompiled.sql,
        equals(
          'SELECT "id", "email", "role" FROM "users" '
          'WHERE "active" = ? AND "role" IN (?, ?) '
          'ORDER BY "created_at" DESC LIMIT ? OFFSET ?',
        ),
      );
      expect(
        sqliteCompiled.parameters,
        equals(<Object?>[true, 'admin', 'editor', 20, 0]),
      );
    });

    test('supports joins, OR conditions, null checks, LIKE, and empty whereIn',
        () {
      final query = from('orders', alias: 'o')
          .select(<String>['o.id', 'u.email AS user_email'])
          .innerJoin('users', 'o.user_id', 'u.id', alias: 'u')
          .whereGt('o.total', 100)
          .whereNotNull('o.paid_at')
          .orWhere('o.vip', true)
          .whereLike('u.email', '%@zest.dev');

      final compiled = query.compile(pg);
      expect(
        compiled.sql,
        equals(
          'SELECT "o"."id", "u"."email" AS "user_email" '
          'FROM "orders" AS "o" '
          'INNER JOIN "users" AS "u" ON "o"."user_id" = "u"."id" '
          'WHERE ("o"."total" > \$1 AND "o"."paid_at" IS NOT NULL) '
          'OR ("o"."vip" = \$2 AND "u"."email" LIKE \$3)',
        ),
      );
      expect(compiled.parameters, equals(<Object?>[100, true, '%@zest.dev']));

      final emptyIn = from('users').whereIn('id', const <int>[]).compile(pg);
      expect(emptyIn.sql, equals('SELECT * FROM "users" WHERE 1 = 0'));
      expect(emptyIn.parameters, isEmpty);
    });

    test(
        'compiles InsertQuery, UpdateQuery, and DeleteQuery with dialect RETURNING',
        () {
      final insert = insertInto('users').values(
          <String, Object?>{'email': 'a@b.com', 'role': 'user'}).returning();

      final pgInsert = insert.compile(pg);
      expect(
        pgInsert.sql,
        equals(
          'INSERT INTO "users" ("email", "role") VALUES (\$1, \$2) RETURNING *',
        ),
      );
      expect(pgInsert.parameters, equals(<Object?>['a@b.com', 'user']));

      final mysqlInsert = insert.compile(mysql);
      expect(
        mysqlInsert.sql,
        equals('INSERT INTO `users` (`email`, `role`) VALUES (?, ?)'),
      );

      final upd = updateTable('users')
          .set(<String, Object?>{'role': 'admin'})
          .where('id', 10)
          .compile(pg);
      expect(
        upd.sql,
        equals('UPDATE "users" SET "role" = \$1 WHERE "id" = \$2'),
      );
      expect(upd.parameters, equals(<Object?>['admin', 10]));

      final del = deleteFrom('users').where('id', 10).compile(sqlite);
      expect(del.sql, equals('DELETE FROM "users" WHERE "id" = ?'));
      expect(del.parameters, equals(<Object?>[10]));
    });

    test(
        'rejects unsafe full-table update/delete and SQL-injection identifiers',
        () {
      expect(
        () => updateTable('users')
            .set(<String, Object?>{'role': 'x'}).compile(pg),
        throwsA(
          isA<DatabaseException>()
              .having((e) => e.code, 'code', 'UNSAFE_FULL_TABLE_UPDATE'),
        ),
      );
      expect(
        () => deleteFrom('users').compile(pg),
        throwsA(
          isA<DatabaseException>()
              .having((e) => e.code, 'code', 'UNSAFE_FULL_TABLE_DELETE'),
        ),
      );

      // Explicitly opted-in full-table mutations succeed.
      final allowedUpd = updateTable('users')
          .set(<String, Object?>{'active': false}).compile(pg,
              allowUnsafeFullTable: true);
      expect(allowedUpd.sql, equals('UPDATE "users" SET "active" = \$1'));

      final allowedDel =
          deleteFrom('users').compile(pg, allowUnsafeFullTable: true);
      expect(allowedDel.sql, equals('DELETE FROM "users"'));

      // Injection attempt in identifier fails.
      expect(
        () => from('users; DROP TABLE users;--').compile(pg),
        throwsA(
          isA<DatabaseException>()
              .having((e) => e.code, 'code', 'INVALID_SQL_IDENTIFIER'),
        ),
      );
    });
  });
}
