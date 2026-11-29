import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _UserEntity implements ZestEntity<int> {
  const _UserEntity({
    this.id,
    required this.email,
    required this.role,
    required this.active,
  });

  factory _UserEntity.fromRow(Map<String, dynamic> row) {
    return _UserEntity(
      id: (row['id'] as num?)?.toInt(),
      email: row['email'] as String,
      role: row['role'] as String,
      active: row['active'] as bool,
    );
  }

  @override
  final int? id;
  final String email;
  final String role;
  final bool active;

  Map<String, dynamic> toRow() => <String, dynamic>{
        'id': id,
        'email': email,
        'role': role,
        'active': active,
      };
}

class _CreateUsersTableMigration implements Migration {
  @override
  String get id => '20261129_01_create_users_table';

  @override
  String get description => 'Create users table';

  @override
  Future<void> up(SqlConnection conn) async {
    final qTable = conn.dialect.quoteIdentifier('users');
    await conn.execute(
      'CREATE TABLE $qTable ('
      'id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'email TEXT NOT NULL, '
      'role TEXT NOT NULL, '
      'active BOOLEAN NOT NULL'
      ')',
    );
  }

  @override
  Future<void> down(SqlConnection conn) async {
    final qTable = conn.dialect.quoteIdentifier('users');
    await conn.execute('DROP TABLE IF EXISTS $qTable');
  }
}

class _CreateAuditLogsMigration implements Migration {
  @override
  String get id => '20261129_02_create_audit_logs';

  @override
  String get description => 'Create audit logs table';

  @override
  Future<void> up(SqlConnection conn) async {
    final qTable = conn.dialect.quoteIdentifier('audit_logs');
    await conn.execute(
      'CREATE TABLE $qTable (id INTEGER PRIMARY KEY AUTOINCREMENT, action TEXT)',
    );
  }

  @override
  Future<void> down(SqlConnection conn) async {
    final qTable = conn.dialect.quoteIdentifier('audit_logs');
    await conn.execute('DROP TABLE IF EXISTS $qTable');
  }
}

void main() {
  for (final dialect in const <SqlDialect>[
    PostgresDialect(),
    MySqlDialect(),
    SqliteDialect(),
  ]) {
    group('MigrationRunner & ZestRepository (${dialect.name})', () {
      test('runs migrations, tracks status, and rolls back cleanly', () async {
        final pool = InMemorySqlDriver(dialect: dialect);
        addTearDown(pool.close);

        final runner = MigrationRunner(
          pool: pool,
          migrations: <Migration>[
            // Out of order intentionally to verify sorting by id.
            _CreateAuditLogsMigration(),
            _CreateUsersTableMigration(),
          ],
        );

        final initialStatus = await runner.status();
        expect(initialStatus, hasLength(2));
        expect(initialStatus.every((MigrationStatus s) => !s.applied), isTrue);

        final applied = await runner.migrateUp();
        expect(
          applied,
          equals(<String>[
            '20261129_01_create_users_table',
            '20261129_02_create_audit_logs',
          ]),
        );
        expect(pool.tableNames, containsAll(<String>['users', 'audit_logs']));

        // Idempotent re-run applies nothing.
        expect(await runner.migrateUp(), isEmpty);

        final afterUpStatus = await runner.status();
        expect(afterUpStatus.every((MigrationStatus s) => s.applied), isTrue);
        expect(afterUpStatus.first.appliedAt, isNotNull);

        // Rollback 1 step removes only audit_logs.
        final rolled1 = await runner.rollback(steps: 1);
        expect(rolled1, equals(<String>['20261129_02_create_audit_logs']));
        expect(pool.tableNames.contains('audit_logs'), isFalse);
        expect(pool.tableNames.contains('users'), isTrue);

        // migrateDown rolls back users too.
        final rolled2 = await runner.migrateDown(steps: 1);
        expect(rolled2, equals(<String>['20261129_01_create_users_table']));
        expect(pool.tableNames.contains('users'), isFalse);
      });

      test('performs full repository CRUD and commits/rolls back transactions',
          () async {
        final pool = InMemorySqlDriver(dialect: dialect);
        final app = Zest(
          config: ZestConfig.empty(),
          handleSignals: false,
          database: pool,
        );

        final runner = MigrationRunner(
          pool: pool,
          migrations: <Migration>[_CreateUsersTableMigration()],
        );
        await runner.migrateUp();

        final users = ZestRepository<_UserEntity, int>(
          pool: pool,
          table: 'users',
          primaryKey: 'id',
          fromRow: _UserEntity.fromRow,
          toRow: (_UserEntity u) => u.toRow(),
        );

        await app.boot();
        expect(app.db, same(pool));

        // Insert & findById.
        final alice = await users.insert(
          const _UserEntity(
            email: 'alice@zest.dev',
            role: 'admin',
            active: true,
          ),
        );
        final bob = await users.insert(
          const _UserEntity(
            email: 'bob@zest.dev',
            role: 'member',
            active: true,
          ),
        );

        expect(alice.id, equals(1));
        expect(bob.id, equals(2));
        expect((await users.findById(1))?.email, equals('alice@zest.dev'));
        expect(await users.findById(999), isNull);
        expect(await users.count(), equals(2));

        // findAll & findOne.
        final admins = await users.findAll(
          where: WhereClause.equals('role', 'admin'),
        );
        expect(admins, hasLength(1));
        expect(admins.first.email, equals('alice@zest.dev'));

        final foundBob =
            await users.findOne(WhereClause.equals('email', 'bob@zest.dev'));
        expect(foundBob?.id, equals(2));

        // Update.
        final updatedBob = await users.update(
          2,
          const _UserEntity(
            email: 'bob@zest.dev',
            role: 'editor',
            active: false,
          ),
        );
        expect(updatedBob.role, equals('editor'));
        expect(updatedBob.active, isFalse);

        // Update missing throws NotFoundException.
        await expectLater(
          users.update(999, updatedBob),
          throwsA(isA<NotFoundException>()),
        );

        // Transaction rollback on exception leaves count unchanged.
        await expectLater(
          app.runInTransaction((SqlTransaction tx) async {
            await users.insert(
              const _UserEntity(
                email: 'temp@zest.dev',
                role: 'member',
                active: true,
              ),
              executor: tx,
            );
            throw StateError('Simulated tx failure');
          }),
          throwsStateError,
        );
        expect(await users.count(), equals(2));

        // Transaction commit persists work.
        final charlie = await users.runInTransaction((SqlTransaction tx) async {
          return users.insert(
            const _UserEntity(
              email: 'charlie@zest.dev',
              role: 'member',
              active: true,
            ),
            executor: tx,
          );
        });
        expect(charlie.id, equals(3));
        expect(await users.count(), equals(3));

        // Delete.
        expect(await users.deleteById(3), equals(1));
        expect(await users.deleteById(3), equals(0));
        expect(await users.count(), equals(2));

        // Zest shutdown closes pool via ZestLifecycle.
        await app.shutdown();
        expect(pool.isClosed, isTrue);
      });
    });
  }
}
