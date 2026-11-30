import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';

import '../di/disposable.dart';
import '../scheduler/cron_scheduler.dart';

/// Eviction strategy applied when [MemoryCache.maxEntries] capacity is reached.
enum CacheEvictionPolicy {
  /// Evicts the least-recently-used entry (`get` / `getOrSet` hits promote
  /// recency).
  lru,

  /// Evicts the oldest inserted/updated entry (FIFO / oldest-first).
  fifo,
}

/// Snapshot of a stored cache value and its expiration metadata.
@immutable
class CacheEntry<T> {
  /// Creates a [CacheEntry].
  const CacheEntry({
    required this.value,
    required this.createdAt,
    this.expiresAt,
  });

  /// Cached payload value.
  final T value;

  /// Timestamp when this entry was inserted or last updated.
  final DateTime createdAt;

  /// Optional expiration timestamp, or `null` if this entry never expires.
  final DateTime? expiresAt;

  /// Returns `true` if this entry has reached or passed [expiresAt] relative
  /// to [now].
  bool isExpiredAt(DateTime now) {
    final expiry = expiresAt;
    return expiry != null && !now.isBefore(expiry);
  }

  /// Whether this entry is expired relative to [DateTime.now].
  bool get isExpired => isExpiredAt(DateTime.now());

  /// Remaining time until expiration relative to [now] (defaults to
  /// [DateTime.now]), returning `null` if no TTL was set or [Duration.zero] if
  /// already expired.
  Duration? remainingTtl([DateTime? now]) {
    final expiry = expiresAt;
    if (expiry == null) {
      return null;
    }
    final remaining = expiry.difference(now ?? DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }
}

/// Asynchronous cache contract enabling seamless swapping between in-memory
/// [MemoryCache] and distributed stores such as Redis or Valkey.
abstract interface class CacheAdapter {
  /// Retrieves the cached value for [key], or `null` if missing or expired.
  Future<T?> get<T>(String key);

  /// Stores [value] under [key] with an optional [ttl].
  Future<void> set<T>(String key, T value, {Duration? ttl});

  /// Removes [key] from the cache if present.
  Future<void> delete(String key);

  /// Removes all entries from the cache.
  Future<void> clear();

  /// Returns `true` if a non-expired entry exists for [key].
  Future<bool> exists(String key);
}

final class _InFlightLoad {
  _InFlightLoad(this.future);

  final Future<Object?> future;
  bool invalidated = false;
}

/// Stampede-safe `getOrSet` extension available on every [CacheAdapter].
extension ZestCacheAdapterExtension on CacheAdapter {
  static final Expando<Map<String, _InFlightLoad>> _adapterInFlight =
      Expando<Map<String, _InFlightLoad>>('zest.cache.inFlight');

  /// Returns a cached value for [key] immediately, or runs [loader] once,
  /// caches the result (with optional [ttl]), and coalesces any concurrent
  /// in-flight misses for the same [key].
  ///
  /// Errors thrown by [loader] are never cached and propagate to all waiting
  /// callers for that in-flight attempt.
  Future<T> getOrSet<T>(
    String key,
    Future<T> Function() loader, {
    Duration? ttl,
  }) {
    if (this case final MemoryCache memory) {
      return memory.getOrSet<T>(key, loader, ttl: ttl);
    }

    final inFlightMap = _adapterInFlight[this] ??= <String, _InFlightLoad>{};
    final existing = inFlightMap[key];
    if (existing != null && !existing.invalidated) {
      return existing.future
          .then((Object? value) => _castCacheValue<T>(key, value));
    }

    late final _InFlightLoad load;
    final future = _loadAndCache<T>(
      key,
      loader,
      ttl: ttl,
      isStillValid: () => !load.invalidated,
    ).whenComplete(() {
      if (identical(inFlightMap[key], load)) {
        inFlightMap.remove(key);
      }
    });

    load = _InFlightLoad(future);
    inFlightMap[key] = load;
    return future;
  }

  Future<T> _loadAndCache<T>(
    String key,
    Future<T> Function() loader, {
    required Duration? ttl,
    required bool Function() isStillValid,
  }) async {
    final existing = await get<T>(key);
    if (existing != null) {
      return existing;
    }

    final value = await Future<T>.sync(loader);
    if (isStillValid()) {
      await set<T>(key, value, ttl: ttl);
    }
    return value;
  }
}

/// High-speed, AOT-safe, bounded in-memory [CacheAdapter] supporting per-entry
/// TTLs, lazy and optional periodic expiration cleanup, LRU/FIFO eviction, and
/// stampede-protected [getOrSet] coalescing.
class MemoryCache implements CacheAdapter, Disposable {
  /// Creates a [MemoryCache].
  ///
  /// - [maxEntries]: Optional maximum number of cached entries before eviction
  ///   runs (must be `>= 1` if provided).
  /// - [defaultTtl]: Optional fallback TTL applied when [set] / [getOrSet] is
  ///   called without an explicit `ttl`.
  /// - [cleanupInterval]: Optional interval for proactive expired-entry sweeps.
  /// - [scheduler]: Optional [CronScheduler] used to run periodic cleanup when
  ///   enabled (defaults to a lightweight `Timer.periodic` if omitted).
  /// - [evictionPolicy]: Strategy used when [maxEntries] is exceeded.
  /// - [clock]: Injectable time source (defaults to [DateTime.now]).
  MemoryCache({
    this.maxEntries,
    this.defaultTtl,
    Duration? cleanupInterval,
    CronScheduler? scheduler,
    this.evictionPolicy = CacheEvictionPolicy.lru,
    DateTime Function()? clock,
  })  : _scheduler = scheduler,
        _clock = clock ?? DateTime.now {
    if (maxEntries != null && maxEntries! < 1) {
      throw ArgumentError.value(
        maxEntries,
        'maxEntries',
        'maxEntries must be at least 1.',
      );
    }
    if (defaultTtl != null && defaultTtl!.isNegative) {
      throw ArgumentError.value(
        defaultTtl,
        'defaultTtl',
        'defaultTtl cannot be negative.',
      );
    }
    if (cleanupInterval != null && cleanupInterval <= Duration.zero) {
      throw ArgumentError.value(
        cleanupInterval,
        'cleanupInterval',
        'cleanupInterval must be greater than Duration.zero.',
      );
    }

    final effectiveInterval = cleanupInterval ??
        (scheduler != null ? const Duration(minutes: 1) : null);
    if (effectiveInterval != null) {
      if (scheduler != null) {
        final jobName = 'zest.memory_cache.cleanup.${identityHashCode(this)}';
        _schedulerJobName = jobName;
        scheduler.every(jobName, effectiveInterval, () {
          if (!_disposed) {
            purgeExpired();
          }
        });
      } else {
        _cleanupTimer = Timer.periodic(effectiveInterval, (_) {
          if (!_disposed) {
            purgeExpired();
          }
        });
      }
    }
  }

  /// Maximum number of entries allowed before eviction occurs, or `null` if
  /// unbounded.
  final int? maxEntries;

  /// Default TTL applied when callers omit `ttl` on [set] or [getOrSet].
  final Duration? defaultTtl;

  /// Eviction policy applied when [maxEntries] is exceeded.
  final CacheEvictionPolicy evictionPolicy;

  final CronScheduler? _scheduler;
  final DateTime Function() _clock;
  final LinkedHashMap<String, CacheEntry<Object?>> _entries =
      LinkedHashMap<String, CacheEntry<Object?>>();
  final Map<String, _InFlightLoad> _inFlight = <String, _InFlightLoad>{};

  Timer? _cleanupTimer;
  String? _schedulerJobName;
  bool _disposed = false;
  int _hits = 0;
  int _misses = 0;
  int _evictions = 0;

  /// Whether [dispose] has been called on this cache instance.
  bool get isDisposed => _disposed;

  /// Current number of stored entries (call [purgeExpired] first to exclude
  /// lazily uncollected expired entries).
  int get length => _entries.length;

  /// Total cache hits recorded by [get] and [getOrSet].
  int get hits => _hits;

  /// Total cache misses recorded by [get] and [getOrSet].
  int get misses => _misses;

  /// Total entries evicted due to [maxEntries] capacity limits.
  int get evictions => _evictions;

  /// Synchronously retrieves raw [CacheEntry] metadata for [key] if present and
  /// unexpired, returning `null` otherwise.
  CacheEntry<T>? entryFor<T>(String key) {
    _ensureNotDisposed();
    final found = _lookupEntry(key, promoteLru: false);
    if (found == null) {
      return null;
    }
    return CacheEntry<T>(
      value: _castCacheValue<T>(key, found.value),
      createdAt: found.createdAt,
      expiresAt: found.expiresAt,
    );
  }

  @override
  Future<T?> get<T>(String key) {
    return Future<T?>.sync(() {
      _ensureNotDisposed();
      final entry = _lookupEntry(key, promoteLru: true);
      if (entry == null) {
        _misses++;
        return null;
      }
      _hits++;
      final value = entry.value;
      if (value == null) {
        return null;
      }
      return _castCacheValue<T>(key, value);
    });
  }

  @override
  Future<void> set<T>(String key, T value, {Duration? ttl}) {
    return Future<void>.sync(() {
      _ensureNotDisposed();
      _writeEntry<T>(key, value, ttl: ttl, invalidateInFlight: true);
    });
  }

  @override
  Future<void> delete(String key) {
    return Future<void>.sync(() {
      _ensureNotDisposed();
      _invalidateInFlight(key);
      _entries.remove(key);
    });
  }

  @override
  Future<void> clear() {
    return Future<void>.sync(() {
      _ensureNotDisposed();
      for (final load in _inFlight.values) {
        load.invalidated = true;
      }
      _inFlight.clear();
      _entries.clear();
    });
  }

  @override
  Future<bool> exists(String key) {
    return Future<bool>.sync(() {
      _ensureNotDisposed();
      return _lookupEntry(key, promoteLru: false) != null;
    });
  }

  /// Returns a cached value for [key] immediately, or runs [loader] once,
  /// caches the loaded result (with optional [ttl]), and coalesces concurrent
  /// in-flight misses for the same [key] to prevent cache stampedes.
  ///
  /// Errors thrown by [loader] are never cached and propagate cleanly to all
  /// callers sharing that in-flight attempt.
  Future<T> getOrSet<T>(
    String key,
    Future<T> Function() loader, {
    Duration? ttl,
  }) {
    return Future<T>.sync(() {
      _ensureNotDisposed();
      if (ttl != null && ttl.isNegative) {
        throw ArgumentError.value(ttl, 'ttl', 'Cache TTL cannot be negative.');
      }

      final cached = _lookupEntry(key, promoteLru: true);
      if (cached != null) {
        _hits++;
        return _castCacheValue<T>(key, cached.value);
      }

      final existingLoad = _inFlight[key];
      if (existingLoad != null && !existingLoad.invalidated) {
        _hits++;
        return existingLoad.future.then(
          (Object? value) => _castCacheValue<T>(key, value),
        );
      }

      _misses++;

      late final _InFlightLoad load;
      final future = Future<T>.sync(loader).then((T value) {
        if (!_disposed && !load.invalidated) {
          _writeEntry<T>(key, value, ttl: ttl, invalidateInFlight: false);
        }
        return value;
      }).whenComplete(() {
        if (identical(_inFlight[key], load)) {
          _inFlight.remove(key);
        }
      });

      load = _InFlightLoad(future);
      _inFlight[key] = load;
      return future;
    });
  }

  /// Removes all expired entries immediately and returns the number purged.
  int purgeExpired() {
    if (_disposed || _entries.isEmpty) {
      return 0;
    }
    final now = _clock();
    final expiredKeys = <String>[];
    for (final mapEntry in _entries.entries) {
      if (mapEntry.value.isExpiredAt(now)) {
        expiredKeys.add(mapEntry.key);
      }
    }
    for (final key in expiredKeys) {
      _entries.remove(key);
    }
    return expiredKeys.length;
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;

    final jobName = _schedulerJobName;
    if (jobName != null) {
      _scheduler?.remove(jobName);
      _schedulerJobName = null;
    }

    for (final load in _inFlight.values) {
      load.invalidated = true;
    }
    _inFlight.clear();
    _entries.clear();
  }

  CacheEntry<Object?>? _lookupEntry(
    String key, {
    required bool promoteLru,
  }) {
    final entry = _entries[key];
    if (entry == null) {
      return null;
    }

    if (entry.isExpiredAt(_clock())) {
      _entries.remove(key);
      return null;
    }

    if (promoteLru && evictionPolicy == CacheEvictionPolicy.lru) {
      _entries.remove(key);
      _entries[key] = entry;
    }
    return entry;
  }

  void _writeEntry<T>(
    String key,
    T value, {
    required Duration? ttl,
    required bool invalidateInFlight,
  }) {
    if (ttl != null && ttl.isNegative) {
      throw ArgumentError.value(ttl, 'ttl', 'Cache TTL cannot be negative.');
    }

    if (invalidateInFlight) {
      _invalidateInFlight(key);
    }

    final effectiveTtl = ttl ?? defaultTtl;
    if (effectiveTtl != null && effectiveTtl <= Duration.zero) {
      _entries.remove(key);
      return;
    }

    final now = _clock();
    final entry = CacheEntry<Object?>(
      value: value,
      createdAt: now,
      expiresAt: effectiveTtl == null ? null : now.add(effectiveTtl),
    );

    // Removing first moves the key to the tail in LinkedHashMap for LRU/FIFO.
    _entries.remove(key);
    _entries[key] = entry;

    _evictIfNeeded();
  }

  void _evictIfNeeded() {
    final limit = maxEntries;
    if (limit == null || _entries.length <= limit) {
      return;
    }

    purgeExpired();

    while (_entries.length > limit && _entries.isNotEmpty) {
      final victimKey = _entries.keys.first;
      _entries.remove(victimKey);
      _evictions++;
    }
  }

  void _invalidateInFlight(String key) {
    final load = _inFlight.remove(key);
    if (load != null) {
      load.invalidated = true;
    }
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('MemoryCache has been disposed.');
    }
  }
}

T _castCacheValue<T>(String key, Object? value) {
  if (value is! T) {
    throw StateError(
      'Cached value for "$key" has type ${value.runtimeType}, expected $T.',
    );
  }
  return value;
}
