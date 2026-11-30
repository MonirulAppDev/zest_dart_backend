import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _SeedUser implements ZestEntity<int> {
  const _SeedUser({
    this.id,
    required this.email,
    required this.role,
    required this.score,
  });

  factory _SeedUser.fromRow(Map<String, dynamic> row) => _SeedUser(
        id: (row['id'] as num?)?.toInt(),
        email: row['email'] as String,
        role: row['role'] as String,
        score: (row['score'] as num).toInt(),
      );

  @override
  final int? id;
  final String email;
  final String role;
  final int score;

  Map<String, dynamic> toRow() => <String, dynamic>{
        'id': id,
        'email': email,
        'role': role,
        'score': score,
      };
}

class _SeedLog {
  final List<String> order = <String>[];
}

class _SharedReferenceSeeder extends DatabaseSeeder {
  const _SharedReferenceSeeder();

  @override
  Future<void> run(SqlPool pool, ZestContainer container) async {
    container.get<_SeedLog>().order.add('reference');
  }
}

class _UsersSeeder extends DatabaseSeeder {
  const _UsersSeeder();

  @override
  Future<void> run(SqlPool pool, ZestContainer container) async {
    final runner = SeederRunner.of(pool, container);
    await const _SharedReferenceSeeder().call(runner);
    container.get<_SeedLog>().order.add('users');

    final userFactory = container.get<ModelFactory<_SeedUser>>();
    await userFactory.create(
      overrides: const <String, dynamic>{
        'email': 'admin@zest.dev',
        'role': 'admin',
      },
    );
    await userFactory.createMany(2, startIndex: 1);
  }
}

class _PostsSeeder extends DatabaseSeeder {
  const _PostsSeeder();

  @override
  Future<void> run(SqlPool pool, ZestContainer container) async {
    final runner = SeederRunner.of(pool, container);
    // Diamond dependency on _SharedReferenceSeeder should run only once by default.
    await const _SharedReferenceSeeder().call(runner);
    container.get<_SeedLog>().order.add('posts');
  }
}

class _DatabaseRootSeeder extends DatabaseSeeder {
  const _DatabaseRootSeeder();

  @override
  Future<void> run(SqlPool pool, ZestContainer container) async {
    final runner = SeederRunner.of(pool, container);
    await const _UsersSeeder().call(runner);
    await const _PostsSeeder().call(runner);
    container.get<_SeedLog>().order.add('root-done');
  }
}

void main() {
  group('ModelFactory, DatabaseSeeder & SeederRunner', () {
    test(
        'ModelFactory produces deterministic seeded data with overrides and persists batches',
        () async {
      final pool = InMemorySqlDriver();
      addTearDown(pool.close);
      await pool.execute(
        'CREATE TABLE "seed_users" ('
        'id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'email TEXT NOT NULL, '
        'role TEXT NOT NULL, '
        'score INTEGER NOT NULL'
        ')',
      );

      final repo = ZestRepository<_SeedUser, int>(
        pool: pool,
        table: 'seed_users',
        primaryKey: 'id',
        fromRow: _SeedUser.fromRow,
        toRow: (_SeedUser u) => u.toRow(),
      );

      ModelFactory<_SeedUser> buildSeededFactory() {
        return ModelFactory.forRepository<_SeedUser, int>(
          repository: repo,
          seed: 2026,
          builder: (FactoryContext ctx) => _SeedUser(
            email: ctx.value<String>('email', () => ctx.email()),
            role: ctx.value<String>(
              'role',
              () => ctx.pick(<String>['member', 'editor']),
            ),
            score: ctx.value<int>('score', () => ctx.intBetween(10, 100)),
          ),
        );
      }

      final factoryA = buildSeededFactory();
      final factoryB = buildSeededFactory();

      final listA = factoryA.makeMany(3);
      final listB = factoryB.makeMany(3);
      for (var i = 0; i < 3; i++) {
        expect(listA[i].email, listB[i].email);
        expect(listA[i].role, listB[i].role);
        expect(listA[i].score, listB[i].score);
      }

      final overridden = factoryA.make(
        index: 5,
        overrides: const <String, dynamic>{
          'email': 'custom@acme.test',
          'score': 999,
        },
      );
      expect(overridden.email, 'custom@acme.test');
      expect(overridden.score, 999);

      final persisted = await factoryA.createMany(
        3,
        overrides: const <String, dynamic>{'role': 'beta'},
      );
      expect(persisted, hasLength(3));
      expect(persisted.map((_SeedUser u) => u.id), <int?>[1, 2, 3]);
      expect(persisted.every((_SeedUser u) => u.role == 'beta'), isTrue);
      expect(await repo.count(), 3);
    });

    test(
        'DatabaseSeeder and SeederRunner execute child seeders in order and deduplicate diamond dependencies',
        () async {
      final pool = InMemorySqlDriver();
      addTearDown(pool.close);
      await pool.execute(
        'CREATE TABLE "seed_users" ('
        'id INTEGER PRIMARY KEY AUTOINCREMENT, '
        'email TEXT NOT NULL, '
        'role TEXT NOT NULL, '
        'score INTEGER NOT NULL'
        ')',
      );

      final repo = ZestRepository<_SeedUser, int>(
        pool: pool,
        table: 'seed_users',
        primaryKey: 'id',
        fromRow: _SeedUser.fromRow,
        toRow: (_SeedUser u) => u.toRow(),
      );

      final log = _SeedLog();
      final container = ZestContainer()
        ..registerSingleton<_SeedLog>(log)
        ..registerSingleton<ModelFactory<_SeedUser>>(
          ModelFactory.forRepository<_SeedUser, int>(
            repository: repo,
            seed: 99,
            builder: (FactoryContext ctx) => _SeedUser(
              email: ctx.value<String>('email', () => ctx.email()),
              role: ctx.value<String>('role', () => 'member'),
              score: ctx.value<int>('score', () => ctx.intBetween(1, 50)),
            ),
          ),
        );
      addTearDown(container.dispose);

      final runner = SeederRunner(pool: pool, container: container);
      await runner.run(const _DatabaseRootSeeder());

      expect(log.order, <String>['reference', 'users', 'posts', 'root-done']);
      expect(runner.executedSeeders, hasLength(4));

      final users = await repo.findAll(orderBy: 'id');
      expect(users, hasLength(3));
      expect(users.first.email, 'admin@zest.dev');
      expect(users.first.role, 'admin');
    });
  });
}
