import 'dart:async';
import 'dart:math';

import '../di/container.dart';
import 'driver.dart';
import 'repository.dart';

/// Immutable build context passed into [ModelFactory] builders, carrying
/// deterministic pseudo-random generators, sequence [index], and [overrides].
class FactoryContext {
  /// Creates a [FactoryContext].
  const FactoryContext({
    required this.index,
    required this.overrides,
    required this.random,
  });

  /// Zero-based item sequence index within a batch or single `make`/`create`.
  final int index;

  /// Explicit field overrides passed to `make` / `create`.
  final Map<String, dynamic> overrides;

  /// Seeded pseudo-random generator associated with the parent [ModelFactory].
  final Random random;

  /// Returns the override value for [key] if present, or evaluates [fallback].
  V value<V>(String key, V Function() fallback) {
    if (overrides.containsKey(key)) {
      return overrides[key] as V;
    }
    return fallback();
  }

  /// Returns an override value for [key] if present, otherwise `null`.
  V? overrideOrNull<V>(String key) =>
      overrides.containsKey(key) ? overrides[key] as V? : null;

  /// Returns a non-negative random integer strictly less than [max].
  int nextInt(int max) => random.nextInt(max);

  /// Returns a pseudo-random integer in `[min, max]` inclusive.
  int intBetween(int min, int max) {
    if (max < min) {
      throw ArgumentError('max ($max) must be >= min ($min).');
    }
    if (max == min) {
      return min;
    }
    return min + random.nextInt(max - min + 1);
  }

  /// Returns a pseudo-random boolean weighted by [probability] (`0.0`–`1.0`).
  bool nextBool([double probability = 0.5]) {
    if (probability <= 0) {
      return false;
    }
    if (probability >= 1) {
      return true;
    }
    return random.nextDouble() < probability;
  }

  /// Picks an element from non-empty [choices] using [random].
  E pick<E>(List<E> choices) {
    if (choices.isEmpty) {
      throw ArgumentError.value(choices, 'choices', 'Must not be empty.');
    }
    return choices[random.nextInt(choices.length)];
  }

  /// Generates a deterministic sample email address incorporating [index] and
  /// [random].
  String email({
    String prefix = 'user',
    String domain = 'example.test',
  }) {
    final token = random.nextInt(9000) + 1000;
    return '$prefix${index + 1}_$token@$domain';
  }

  /// Generates a URL-safe deterministic slug combining [prefix] and [index].
  String slug(String prefix) {
    final normalized = prefix
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final stem = normalized.isEmpty ? 'item' : normalized;
    return '$stem-${index + 1}';
  }
}

/// Factory builder producing deterministic test/seed models [T] with
/// per-call overrides and optional repository persistence.
class ModelFactory<T> {
  /// Creates a [ModelFactory] backed by [builder] and an optional
  /// deterministic PRNG [seed] and [persist] callback.
  ModelFactory(
    T Function(FactoryContext context) builder, {
    int? seed,
    Future<T> Function(T entity)? persist,
  })  : _builder = builder,
        _random = Random(seed),
        _persist = persist;

  /// Convenience factory using `(int index, Map<String, dynamic> overrides)`
  /// when random generation helpers are unneeded.
  factory ModelFactory.indexed(
    T Function(int index, Map<String, dynamic> overrides) builder, {
    int? seed,
    Future<T> Function(T entity)? persist,
  }) {
    return ModelFactory<T>(
      (FactoryContext ctx) => builder(ctx.index, ctx.overrides),
      seed: seed,
      persist: persist,
    );
  }

  /// Convenience factory wired directly to a [ZestRepository.insert] persister.
  static ModelFactory<T> forRepository<T extends ZestEntity<ID>, ID>({
    required ZestRepository<T, ID> repository,
    required T Function(FactoryContext context) builder,
    int? seed,
  }) {
    return ModelFactory<T>(
      builder,
      seed: seed,
      persist: (T entity) => repository.insert(entity),
    );
  }

  final T Function(FactoryContext context) _builder;
  final Random _random;
  final Future<T> Function(T entity)? _persist;

  /// Builds an in-memory instance [T] without persisting it to the database.
  T make({
    int index = 0,
    Map<String, dynamic> overrides = const <String, dynamic>{},
  }) {
    final ctx = FactoryContext(
      index: index,
      overrides: Map<String, dynamic>.unmodifiable(overrides),
      random: _random,
    );
    return _builder(ctx);
  }

  /// Builds [count] in-memory instances starting at [startIndex].
  List<T> makeMany(
    int count, {
    int startIndex = 0,
    Map<String, dynamic> overrides = const <String, dynamic>{},
  }) {
    RangeError.checkNotNegative(count, 'count');
    return List<T>.generate(
      count,
      (int offset) => make(index: startIndex + offset, overrides: overrides),
      growable: false,
    );
  }

  /// Builds and persists a single instance [T] using [persist] or the
  /// configured factory persister.
  Future<T> create({
    int index = 0,
    Map<String, dynamic> overrides = const <String, dynamic>{},
    Future<T> Function(T entity)? persist,
  }) async {
    final saveFn = persist ?? _persist;
    if (saveFn == null) {
      throw StateError(
        'ModelFactory<$T>.create() requires a persist callback or repository.',
      );
    }
    final instance = make(index: index, overrides: overrides);
    return saveFn(instance);
  }

  /// Builds and persists [count] instances sequentially starting at
  /// [startIndex].
  Future<List<T>> createMany(
    int count, {
    int startIndex = 0,
    Map<String, dynamic> overrides = const <String, dynamic>{},
    Future<T> Function(T entity)? persist,
  }) async {
    RangeError.checkNotNegative(count, 'count');
    final saveFn = persist ?? _persist;
    if (saveFn == null) {
      throw StateError(
        'ModelFactory<$T>.createMany() requires a persist callback or repository.',
      );
    }

    final created = <T>[];
    for (var i = 0; i < count; i++) {
      final instance = make(index: startIndex + i, overrides: overrides);
      created.add(await saveFn(instance));
    }
    return List<T>.unmodifiable(created);
  }
}

/// Composable database seeder contract for populating development, test, or
/// reference data using [SqlPool] and [ZestContainer].
abstract class DatabaseSeeder {
  /// Creates a [DatabaseSeeder].
  const DatabaseSeeder();

  /// Executes seed logic against [pool] and [container].
  Future<void> run(SqlPool pool, ZestContainer container);

  /// Invokes `this` seeder through [runner] so nested child seeders participate
  /// in ordering and duplicate-run protection.
  Future<void> call(SeederRunner runner) => runner.call(this);
}

/// Orchestrates ordered execution of [DatabaseSeeder] graphs with optional
/// duplicate-type protection.
class SeederRunner {
  /// Creates a [SeederRunner] bound to [pool] and [container].
  SeederRunner({
    required this.pool,
    required this.container,
    this.runOncePerType = true,
  });

  static const Symbol _zoneKey = #zest.seederRunner;

  /// Returns the active [SeederRunner] in the current [Zone], or `null` when
  /// called outside [run] / [runAll].
  static SeederRunner? get current {
    final runner = Zone.current[_zoneKey];
    return runner is SeederRunner ? runner : null;
  }

  /// Resolves the active [SeederRunner] from the current [Zone] (or
  /// [container]) or creates a new runner bound to [pool] and [container].
  static SeederRunner of(SqlPool pool, ZestContainer container) {
    return current ??
        container.tryGet<SeederRunner>() ??
        SeederRunner(pool: pool, container: container);
  }

  /// Target SQL pool passed to seeders.
  final SqlPool pool;

  /// Root DI container passed to seeders.
  final ZestContainer container;

  /// When `true` (default), a seeder class runs at most once per runner pass,
  /// preventing duplicate inserts in diamond seeder graphs.
  final bool runOncePerType;

  final Set<Type> _executedTypes = <Type>{};
  final List<DatabaseSeeder> _executedSeeders = <DatabaseSeeder>[];

  /// Ordered list of seeders executed so far.
  List<DatabaseSeeder> get executedSeeders =>
      List<DatabaseSeeder>.unmodifiable(_executedSeeders);

  /// Executes [seeder] (and any child seeders it triggers via `call(runner)`)
  /// inside an active [SeederRunner] zone.
  Future<void> run(DatabaseSeeder seeder) {
    return runZoned<Future<void>>(
      () => call(seeder),
      zoneValues: <Object?, Object?>{_zoneKey: this},
    );
  }

  /// Executes [seeders] sequentially inside an active [SeederRunner] zone.
  Future<void> runAll(Iterable<DatabaseSeeder> seeders) {
    return runZoned<Future<void>>(
      () => callAll(seeders),
      zoneValues: <Object?, Object?>{_zoneKey: this},
    );
  }

  /// Executes [seeder] using this runner, skipping repeat invocations of the
  /// same concrete [Type] when [runOncePerType] is `true`.
  Future<void> call(DatabaseSeeder seeder) async {
    if (runOncePerType && !_executedTypes.add(seeder.runtimeType)) {
      return;
    }
    _executedSeeders.add(seeder);
    await seeder.run(pool, container);
  }

  /// Executes each seeder in [seeders] sequentially in iteration order.
  Future<void> callAll(Iterable<DatabaseSeeder> seeders) async {
    for (final seeder in seeders) {
      await call(seeder);
    }
  }
}
