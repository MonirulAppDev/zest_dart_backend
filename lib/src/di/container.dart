import 'dart:async';

import 'package:meta/meta.dart';

import '../core/lifecycle.dart';
import 'di_exceptions.dart';
import 'disposable.dart';

enum _RegistrationKind {
  singleton,
  lazySingleton,
  factory,
  scoped,
}

final class _Registration {
  _Registration.singleton(Object this.instance)
      : kind = _RegistrationKind.singleton;

  _Registration.lazySingleton(Object Function(ZestContainer c) factory)
      : kind = _RegistrationKind.lazySingleton,
        containerFactory = factory;

  _Registration.factory(Object Function(ZestContainer c) factory)
      : kind = _RegistrationKind.factory,
        containerFactory = factory;

  _Registration.scoped(Object Function(ZestScope scope) factory)
      : kind = _RegistrationKind.scoped,
        scopeFactory = factory;

  final _RegistrationKind kind;
  Object? instance;
  Object Function(ZestContainer c)? containerFactory;
  Object Function(ZestScope scope)? scopeFactory;
}

/// Zero-reflection, AOT-safe dependency injection container and service
/// registry with O(1) `Type`-keyed lookups.
class ZestContainer {
  /// Creates an empty [ZestContainer].
  ///
  /// When [onLifecycleRegistered] is provided, any eager singleton registered
  /// via [registerSingleton] that implements [ZestLifecycle] is forwarded to
  /// that callback automatically.
  ZestContainer({
    void Function(ZestLifecycle hook)? onLifecycleRegistered,
  }) : _onLifecycleRegistered = onLifecycleRegistered;

  final void Function(ZestLifecycle hook)? _onLifecycleRegistered;

  // Hot path: direct Type-keyed map avoids Record allocations for unnamed deps.
  final Map<Type, _Registration> _unnamed = <Type, _Registration>{};
  final Map<(Type, String), _Registration> _named =
      <(Type, String), _Registration>{};
  final Map<Type, _Registration?> _unnamedOverrideSnapshots =
      <Type, _Registration?>{};
  final Map<(Type, String), _Registration?> _namedOverrideSnapshots =
      <(Type, String), _Registration?>{};

  final List<Object> _disposables = <Object>[];
  final Set<(Type, String?)> _activeResolutionChain = <(Type, String?)>{};

  /// Registers an eager singleton [instance] for type [T].
  ///
  /// If [instance] implements [ZestLifecycle] and this container is attached to
  /// a [Zest] application, it is automatically registered with the lifecycle
  /// manager. Any [Disposable] or [AsyncDisposable] singleton is disposed in
  /// reverse creation order during container/application shutdown.
  ZestContainer registerSingleton<T extends Object>(
    T instance, {
    String? name,
    bool registerLifecycle = true,
  }) {
    if (registerLifecycle && instance is ZestLifecycle) {
      _onLifecycleRegistered?.call(instance);
    }
    _putRegistration(T, name, _Registration.singleton(instance));
    _trackDisposable(_disposables, instance);
    return this;
  }

  /// Registers a lazy singleton [factory] for type [T].
  ///
  /// The factory runs once upon the first [get] / [tryGet] resolution and
  /// caches the created instance thereafter.
  ZestContainer registerLazySingleton<T extends Object>(
    T Function(ZestContainer c) factory, {
    String? name,
  }) {
    _putRegistration(T, name, _Registration.lazySingleton(factory));
    return this;
  }

  /// Registers a transient [factory] for type [T] that creates a new instance
  /// on every [get] / [tryGet] call.
  ZestContainer registerFactory<T extends Object>(
    T Function(ZestContainer c) factory, {
    String? name,
  }) {
    _putRegistration(T, name, _Registration.factory(factory));
    return this;
  }

  /// Registers a request-scoped [factory] for type [T].
  ///
  /// Scoped services must be resolved from a child [ZestScope] created via
  /// [createScope]; resolving them directly on the root [ZestContainer] throws
  /// [ScopedDependencyException].
  ZestContainer registerScoped<T extends Object>(
    T Function(ZestScope scope) factory, {
    String? name,
  }) {
    _putRegistration(T, name, _Registration.scoped(factory));
    return this;
  }

  /// Resolves a registered dependency of type [T].
  ///
  /// Throws [DependencyNotFoundException] if unregistered,
  /// [ScopedDependencyException] if registered via [registerScoped], or
  /// [CircularDependencyException] if factory resolution creates a cycle.
  T get<T extends Object>({String? name}) {
    final registration = _findRegistration(T, name);
    if (registration == null) {
      throw DependencyNotFoundException(type: T, name: name);
    }
    if (registration.kind == _RegistrationKind.scoped) {
      throw ScopedDependencyException(type: T, name: name);
    }
    return _resolveNonScoped<T>(registration, name);
  }

  /// Alias for [get].
  T read<T extends Object>({String? name}) => get<T>(name: name);

  /// Safely resolves [T], returning `null` if unregistered or scoped-only.
  T? tryGet<T extends Object>({String? name}) {
    final registration = _findRegistration(T, name);
    if (registration == null || registration.kind == _RegistrationKind.scoped) {
      return null;
    }
    return _resolveNonScoped<T>(registration, name);
  }

  /// Returns `true` if a registration exists for [T] and optional [name].
  bool isRegistered<T extends Object>({String? name}) {
    return _findRegistration(T, name) != null;
  }

  /// Returns an unmodifiable snapshot of registered dependency types, names,
  /// lifetimes, and initialization status for diagnostics inspection.
  List<({Type type, String? name, String lifetime, bool initialized})>
      inspectRegistrations() {
    final entries =
        <({Type type, String? name, String lifetime, bool initialized})>[
      for (final entry in _unnamed.entries)
        (
          type: entry.key,
          name: null,
          lifetime: entry.value.kind.name,
          initialized: entry.value.instance != null,
        ),
      for (final entry in _named.entries)
        (
          type: entry.key.$1,
          name: entry.key.$2,
          lifetime: entry.value.kind.name,
          initialized: entry.value.instance != null,
        ),
    ];
    return List.unmodifiable(entries);
  }

  /// Creates an isolated child [ZestScope] for per-request scoped dependencies.
  ZestScope createScope() => ZestScope._(this);

  /// Replaces any existing registration (or registers a new singleton) for [T]
  /// with [instance] — primarily useful for mocking in tests.
  ZestContainer overrideWith<T extends Object>(
    T instance, {
    String? name,
  }) {
    _putRegistration(T, name, _Registration.singleton(instance));
    _trackDisposable(_disposables, instance);
    return this;
  }

  /// Replaces any existing registration for [T] with [instance] while
  /// snapshotting the prior registration so [resetOverrides] can restore it.
  @internal
  ZestContainer overrideWithSnapshot<T extends Object>(
    T instance, {
    String? name,
  }) {
    final replacement = _Registration.singleton(instance);
    if (name == null) {
      _applySnapshotOverride<Type>(
        T,
        _unnamedOverrideSnapshots,
        _unnamed,
        replacement,
      );
    } else {
      _applySnapshotOverride<(Type, String)>(
        (T, name),
        _namedOverrideSnapshots,
        _named,
        replacement,
      );
    }
    _trackDisposable(_disposables, instance);
    return this;
  }

  /// Restores all registrations replaced via [overrideWithSnapshot] back to
  /// their original state (or removes entries that did not exist before).
  @internal
  void resetOverrides() {
    _restoreOverrideSnapshots<Type>(_unnamedOverrideSnapshots, _unnamed);
    _restoreOverrideSnapshots<(Type, String)>(
        (_namedOverrideSnapshots), _named);
  }

  /// Disposes all tracked [Disposable] and [AsyncDisposable] singleton
  /// instances in reverse creation order.
  ///
  /// When [timeout] is provided, total disposal time is bounded by [timeout]
  /// (useful during graceful application shutdown).
  Future<bool> dispose({
    Duration? timeout,
    void Function(Object instance, Object error, StackTrace stackTrace)?
        onError,
    void Function(
            Object instance, TimeoutException error, StackTrace stackTrace)?
        onTimeout,
  }) {
    return _disposeReversed(
      _disposables,
      timeout: timeout,
      onError: onError,
      onTimeout: onTimeout,
    );
  }

  /// Clears all registrations and active resolution state.
  ///
  /// When [dispose] is `true` (the default), all tracked `Disposable` and
  /// `AsyncDisposable` singletons are disposed in reverse creation order first.
  Future<void> reset({bool dispose = true}) async {
    if (dispose) {
      await _disposeReversed(_disposables);
    } else {
      _disposables.clear();
    }
    _unnamed.clear();
    _named.clear();
    _unnamedOverrideSnapshots.clear();
    _namedOverrideSnapshots.clear();
    _activeResolutionChain.clear();
  }

  T _resolveNonScoped<T extends Object>(
    _Registration registration,
    String? name,
  ) {
    if (registration.kind == _RegistrationKind.singleton) {
      return registration.instance as T;
    }

    if (registration.kind == _RegistrationKind.lazySingleton) {
      final cached = registration.instance;
      if (cached != null) {
        return cached as T;
      }
      return _runWithCycleCheck<T>(
        _activeResolutionChain,
        T,
        name,
        () {
          final created = registration.containerFactory!(this) as T;
          registration.instance = created;
          registration.containerFactory = null;
          _trackDisposable(_disposables, created);
          return created;
        },
      );
    }

    return _runWithCycleCheck<T>(
      _activeResolutionChain,
      T,
      name,
      () => registration.containerFactory!(this) as T,
    );
  }

  _Registration? _findRegistration(Type type, String? name) {
    return name == null ? _unnamed[type] : _named[(type, name)];
  }

  void _putRegistration(Type type, String? name, _Registration registration) {
    final existing = name == null ? _unnamed[type] : _named[(type, name)];
    final oldInstance = existing?.instance;
    if (oldInstance != null) {
      _disposables.removeWhere((Object item) => identical(item, oldInstance));
    }
    if (name == null) {
      _unnamed[type] = registration;
    } else {
      _named[(type, name)] = registration;
    }
  }

  void _applySnapshotOverride<K>(
    K key,
    Map<K, _Registration?> snapshots,
    Map<K, _Registration> registry,
    _Registration replacement,
  ) {
    final previous = registry[key];
    final originalSnapshot = snapshots.putIfAbsent(key, () => previous);
    final previousInstance = previous?.instance;
    if (previousInstance != null &&
        !identical(previousInstance, originalSnapshot?.instance)) {
      _disposables.removeWhere(
        (Object item) => identical(item, previousInstance),
      );
    }
    registry[key] = replacement;
  }

  void _restoreOverrideSnapshots<K>(
    Map<K, _Registration?> snapshots,
    Map<K, _Registration> registry,
  ) {
    for (final entry in snapshots.entries) {
      final currentInstance = registry[entry.key]?.instance;
      final original = entry.value;
      if (currentInstance != null &&
          !identical(currentInstance, original?.instance)) {
        _disposables.removeWhere(
          (Object item) => identical(item, currentInstance),
        );
      }
      if (original == null) {
        registry.remove(entry.key);
      } else {
        registry[entry.key] = original;
        final originalInstance = original.instance;
        if (originalInstance != null &&
            !_disposables.any(
              (Object item) => identical(item, originalInstance),
            )) {
          _trackDisposable(_disposables, originalInstance);
        }
      }
    }
    snapshots.clear();
  }
}

/// Isolated child dependency scope (typically one per incoming HTTP request).
///
/// Resolves `registerScoped` registrations once per scope instance, delegates
/// singletons and factories up to its parent [ZestContainer], and disposes
/// all scoped `Disposable`/`AsyncDisposable` instances when [disposeScope]
/// completes.
class ZestScope {
  ZestScope._(this._parent);

  final ZestContainer _parent;

  /// Parent root [ZestContainer] that spawned this scope.
  ZestContainer get parent => _parent;

  final Map<Type, Object> _scopedInstances = <Type, Object>{};
  final Map<(Type, String), Object> _scopedNamedInstances =
      <(Type, String), Object>{};
  final List<Object> _disposables = <Object>[];
  final Set<(Type, String?)> _activeResolutionChain = <(Type, String?)>{};

  Future<void>? _disposeFuture;
  bool _isDisposed = false;

  /// Whether [disposeScope] has been called on this scope.
  bool get isDisposed => _isDisposed;

  /// Resolves [T] from this scope or delegates non-scoped registrations to the
  /// parent [ZestContainer].
  T get<T extends Object>({String? name}) {
    _ensureNotDisposed(T, name);

    final cached = _findLocalInstance(T, name);
    if (cached != null) {
      return cached as T;
    }

    final registration = _parent._findRegistration(T, name);
    if (registration == null) {
      throw DependencyNotFoundException(type: T, name: name);
    }

    if (registration.kind != _RegistrationKind.scoped) {
      return _parent._resolveNonScoped<T>(registration, name);
    }

    return _runWithCycleCheck<T>(
      _activeResolutionChain,
      T,
      name,
      () {
        final created = registration.scopeFactory!(this) as T;
        _putLocalInstance(T, name, created);
        _trackDisposable(_disposables, created);
        return created;
      },
    );
  }

  /// Alias for [get].
  T read<T extends Object>({String? name}) => get<T>(name: name);

  /// Safely resolves [T] within this scope, returning `null` if unregistered.
  T? tryGet<T extends Object>({String? name}) {
    _ensureNotDisposed(T, name);

    final cached = _findLocalInstance(T, name);
    if (cached != null) {
      return cached as T;
    }

    final registration = _parent._findRegistration(T, name);
    if (registration == null) {
      return null;
    }

    if (registration.kind != _RegistrationKind.scoped) {
      return _parent._resolveNonScoped<T>(registration, name);
    }

    return get<T>(name: name);
  }

  /// Returns `true` if [T] is overridden locally in this scope or registered in
  /// the parent [ZestContainer].
  bool isRegistered<T extends Object>({String? name}) {
    return _findLocalInstance(T, name) != null ||
        _parent.isRegistered<T>(name: name);
  }

  /// Binds or overrides [instance] locally within this scope only.
  ZestScope overrideWith<T extends Object>(T instance, {String? name}) {
    _ensureNotDisposed(T, name);
    _putLocalInstance(T, name, instance);
    _trackDisposable(_disposables, instance);
    return this;
  }

  /// Disposes all [Disposable] and [AsyncDisposable] instances created within
  /// this scope in reverse creation order.
  ///
  /// Idempotent: subsequent calls return the same completion future.
  Future<void> disposeScope() {
    final existing = _disposeFuture;
    if (existing != null) {
      return existing;
    }

    _isDisposed = true;
    final future = _performDisposeScope();
    _disposeFuture = future;
    return future;
  }

  Future<void> _performDisposeScope() async {
    try {
      await _disposeReversed(_disposables);
    } finally {
      _scopedInstances.clear();
      _scopedNamedInstances.clear();
      _activeResolutionChain.clear();
    }
  }

  void _ensureNotDisposed(Type type, String? name) {
    if (_isDisposed) {
      throw ScopedDependencyException(
        type: type,
        name: name,
        message: 'Cannot resolve ${DiException.formatKey(type, name)} '
            'from a disposed ZestScope.',
      );
    }
  }

  Object? _findLocalInstance(Type type, String? name) {
    return name == null
        ? _scopedInstances[type]
        : _scopedNamedInstances[(type, name)];
  }

  void _putLocalInstance(Type type, String? name, Object instance) {
    final previous = _findLocalInstance(type, name);
    if (previous != null) {
      _disposables.removeWhere((Object item) => identical(item, previous));
    }
    if (name == null) {
      _scopedInstances[type] = instance;
    } else {
      _scopedNamedInstances[(type, name)] = instance;
    }
  }
}

T _runWithCycleCheck<T extends Object>(
  Set<(Type, String?)> activeChain,
  Type type,
  String? name,
  T Function() create,
) {
  final key = (type, name);
  if (activeChain.contains(key)) {
    final cycle = <String>[
      for (final entry in activeChain)
        DiException.formatKey(entry.$1, entry.$2),
      DiException.formatKey(type, name),
    ];
    throw CircularDependencyException(
      type: type,
      name: name,
      cycle: cycle,
    );
  }

  activeChain.add(key);
  try {
    return create();
  } finally {
    activeChain.remove(key);
  }
}

void _trackDisposable(List<Object> disposables, Object instance) {
  if (instance is AsyncDisposable || instance is Disposable) {
    disposables.add(instance);
  }
}

Future<bool> _disposeReversed(
  List<Object> disposables, {
  Duration? timeout,
  void Function(Object instance, Object error, StackTrace stackTrace)? onError,
  void Function(Object instance, TimeoutException error, StackTrace stackTrace)?
      onTimeout,
}) async {
  Object? firstError;
  StackTrace? firstStackTrace;
  var timedOut = false;
  final stopwatch = timeout == null ? null : (Stopwatch()..start());

  while (disposables.isNotEmpty) {
    final instance = disposables.removeLast();

    Duration? remaining;
    if (timeout != null && stopwatch != null) {
      remaining = timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        timedOut = true;
        final timeoutError = TimeoutException(
          'Disposal timed out for ${instance.runtimeType}.',
          timeout,
        );
        if (onTimeout != null) {
          onTimeout(instance, timeoutError, StackTrace.current);
        } else {
          firstError ??= timeoutError;
          firstStackTrace ??= StackTrace.current;
        }
        break;
      }
    }

    try {
      if (instance is AsyncDisposable) {
        final disposeFuture = Future<void>.sync(instance.dispose);
        if (remaining != null) {
          unawaited(
            disposeFuture.catchError((Object _, StackTrace __) {}),
          );
          await disposeFuture.timeout(remaining);
        } else {
          await disposeFuture;
        }
      } else if (instance is Disposable) {
        instance.dispose();
      }
    } on TimeoutException catch (error, stackTrace) {
      timedOut = true;
      if (onTimeout != null) {
        onTimeout(instance, error, stackTrace);
      } else {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
      break;
    } catch (error, stackTrace) {
      if (onError != null) {
        onError(instance, error, stackTrace);
      } else {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
  }

  if (firstError != null) {
    Error.throwWithStackTrace(firstError, firstStackTrace!);
  }
  return timedOut;
}
