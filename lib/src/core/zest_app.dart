import 'dart:async';
import 'dart:io';

import '../cache/cache_store.dart';
import '../concurrency/isolate_pool.dart';
import '../config/zest_options.dart';
import '../db/driver.dart';
import '../di/container.dart';
import '../errors/problem_details.dart';
import '../http/request.dart';
import '../http/router.dart';
import '../http/server.dart';
import '../middleware/middleware.dart';
import '../scheduler/cron_scheduler.dart';
import '../validation/dto.dart';
import '../validation/schema.dart';
import 'config.dart';
import 'lifecycle.dart';

/// Core Zest application orchestrator managing configuration, sequential
/// startup initialization, OS signal handling, and bounded graceful shutdown.
class Zest {
  /// Creates a [Zest] application instance backed by [config].
  ///
  /// Initial [hooks] are registered in iteration order. Set [handleSignals] to
  /// `false` to disable process signal listeners, or pass custom
  /// [signalStreams] for deterministic testing.
  Zest({
    ZestConfig? config,
    Iterable<ZestLifecycle> hooks = const <ZestLifecycle>[],
    this.handleSignals = true,
    Iterable<Stream<ProcessSignal>>? signalStreams,
    ZestErrorHandler? onError,
    this.errorFormat = ErrorFormatMode.zestJson,
    IsolatePool? isolatePool,
    CronScheduler? scheduler,
    SqlPool? database,
    CacheAdapter? cache,
  })  : config = config ?? ZestConfig(),
        _signalStreams = signalStreams?.toList(growable: false),
        _onError = onError {
    container = ZestContainer(
      onLifecycleRegistered: _registerLifecycleFromContainer,
    );
    container.registerSingleton<ZestErrorFormatter>(
      errorFormatter,
      registerLifecycle: false,
    );
    registerAll(hooks);
    if (isolatePool != null) {
      registerSingleton<IsolatePool>(isolatePool);
    }
    if (scheduler != null) {
      registerSingleton<CronScheduler>(scheduler);
    }
    if (database != null) {
      registerSingleton<SqlPool>(database);
    }
    if (cache != null) {
      registerSingleton<CacheAdapter>(cache);
    }
  }

  /// Active immutable application configuration.
  final ZestConfig config;

  /// Root dependency injection container for this application.
  late final ZestContainer container;

  /// Ergonomic alias for [container].
  ZestContainer get di => container;

  /// Radix-tree HTTP router for registering endpoints and route groups.
  final ZestRouter router = ZestRouter();

  /// Global DTO codec registry used by `req.bindBody<T>()`.
  final ZestCodecRegistry codecs = ZestCodecRegistry();

  /// Typed configuration options registry validated on startup (`boot()`).
  final OptionsRegistry optionsRegistry = OptionsRegistry();

  /// HTTP error response format (`ErrorFormatMode.zestJson` or
  /// `ErrorFormatMode.problemJson`).
  final ErrorFormatMode errorFormat;

  /// Shared error formatter honoring [errorFormat] and [ZestConfig.isProduction].
  late final ZestErrorFormatter errorFormatter = ZestErrorFormatter(
    mode: errorFormat,
    isProduction: config.isProduction,
  );

  /// Whether [boot] subscribes to `SIGINT` (and `SIGTERM` on non-Windows OS).
  final bool handleSignals;

  final List<Stream<ProcessSignal>>? _signalStreams;
  final ZestErrorHandler? _onError;

  final List<ZestLifecycle> _hooks = <ZestLifecycle>[];
  final List<ZestLifecycle> _initializedHooks = <ZestLifecycle>[];
  final List<StreamSubscription<ProcessSignal>> _signalSubscriptions =
      <StreamSubscription<ProcessSignal>>[];
  final List<ZestLifecycleError> _shutdownErrors = <ZestLifecycleError>[];

  ZestServer? _server;
  ZestLifecycleState _state = ZestLifecycleState.created;
  Completer<void>? _initLoopCompleter;
  Completer<void>? _doneCompleter;
  Future<void>? _shutdownFuture;
  Future<void>? _shutdownHooksFuture;
  bool _shutdownRequested = false;
  bool _shutdownTimedOut = false;

  /// Current lifecycle state of this application.
  ZestLifecycleState get state => _state;

  /// Active HTTP server created by [listen], or `null` if not listening.
  ZestServer? get server => _server;

  /// Bound HTTP listen port if [listen] is active, otherwise `null`.
  int? get port => _server?.port;

  /// Whether initialization finished and the application is running.
  bool get isRunning => _state == ZestLifecycleState.running;

  /// Whether graceful shutdown exceeded [ZestConfig.shutdownTimeout].
  bool get shutdownTimedOut => _shutdownTimedOut;

  /// Unmodifiable list of registered lifecycle hooks in registration order.
  List<ZestLifecycle> get hooks => List<ZestLifecycle>.unmodifiable(_hooks);

  /// Unmodifiable list of errors or timeouts captured during shutdown.
  List<ZestLifecycleError> get shutdownErrors =>
      List<ZestLifecycleError>.unmodifiable(_shutdownErrors);

  /// Completes once graceful shutdown finishes.
  Future<void> get done => (_doneCompleter ??= Completer<void>()).future;

  /// Registers a lifecycle [hook] to run `onInit` in registration order and
  /// `onShutdown` in reverse registration order.
  ///
  /// Throws [StateError] if called after [boot] or [start].
  Zest register(ZestLifecycle hook) {
    if (_state != ZestLifecycleState.created) {
      throw StateError(
        'Cannot register lifecycle hooks while application is ${_state.name}.',
      );
    }
    _hooks.add(hook);
    return this;
  }

  /// Registers multiple lifecycle [hooks] in iteration order.
  Zest registerAll(Iterable<ZestLifecycle> hooks) {
    for (final hook in hooks) {
      register(hook);
    }
    return this;
  }

  /// Registers an eager singleton [instance] in [container].
  ///
  /// If [instance] implements [ZestLifecycle], it is automatically registered
  /// with the application lifecycle manager.
  Zest registerSingleton<T extends Object>(T instance, {String? name}) {
    container.registerSingleton<T>(instance, name: name);
    return this;
  }

  /// Registers a lazy singleton [factory] in [container].
  Zest registerLazySingleton<T extends Object>(
    T Function(ZestContainer c) factory, {
    String? name,
  }) {
    container.registerLazySingleton<T>(factory, name: name);
    return this;
  }

  /// Registers a transient [factory] in [container].
  Zest registerFactory<T extends Object>(
    T Function(ZestContainer c) factory, {
    String? name,
  }) {
    container.registerFactory<T>(factory, name: name);
    return this;
  }

  /// Registers a request-scoped [factory] in [container].
  Zest registerScoped<T extends Object>(
    T Function(ZestScope scope) factory, {
    String? name,
  }) {
    container.registerScoped<T>(factory, name: name);
    return this;
  }

  /// Resolves a registered dependency of type [T] from [container].
  T resolve<T extends Object>({String? name}) => container.get<T>(name: name);

  /// Alias for [resolve].
  T read<T extends Object>({String? name}) => container.get<T>(name: name);

  /// Safely resolves [T] from [container], returning `null` if unavailable.
  T? tryGet<T extends Object>({String? name}) =>
      container.tryGet<T>(name: name);

  /// Binds a strongly-typed options object [T] from [config], registers both
  /// `T` and `ZestOptions<T>` in [container], and optionally validates [T]
  /// during [boot] when [validateOnStart] is `true`.
  Zest configureOptions<T extends Object>(
    OptionsBinder<T> binder, {
    OptionsValidator<T>? validate,
    bool validateOnStart = true,
  }) {
    optionsRegistry.register<T>(
      config: config,
      container: container,
      binder: binder,
      validate: validate,
      validateOnStart: validateOnStart,
    );
    return this;
  }

  /// Resolves a strongly-typed options object [T] configured via
  /// [configureOptions].
  T getOptions<T extends Object>() => container.getOptions<T>();

  /// Registered [IsolatePool] in [container], or `null` if not configured.
  IsolatePool? get isolatePool => container.tryGet<IsolatePool>();

  /// Registered [CronScheduler] in [container], or `null` if not configured.
  CronScheduler? get scheduler => container.tryGet<CronScheduler>();

  /// Registered [SqlPool] in [container], or `null` if not configured.
  SqlPool? get db => container.tryGet<SqlPool>();

  /// Registered [CacheAdapter] in [container], or `null` if not configured.
  CacheAdapter? get cache =>
      container.tryGet<CacheAdapter>() ?? container.tryGet<MemoryCache>();

  /// Registers [cache] as the application's [CacheAdapter] singleton and
  /// returns `this`.
  Zest useCache(CacheAdapter cache) {
    container.registerSingleton<CacheAdapter>(
      cache,
      registerLifecycle: _state == ZestLifecycleState.created,
    );
    return this;
  }

  /// Creates, registers, and returns a [MemoryCache] managed by this
  /// application's container (disposed automatically on shutdown).
  MemoryCache useMemoryCache({
    int? maxEntries,
    Duration? defaultTtl,
    Duration? cleanupInterval,
    CronScheduler? scheduler,
    CacheEvictionPolicy evictionPolicy = CacheEvictionPolicy.lru,
    DateTime Function()? clock,
  }) {
    final effectiveScheduler = scheduler ?? this.scheduler;
    final memoryCache = MemoryCache(
      maxEntries: maxEntries,
      defaultTtl: defaultTtl,
      cleanupInterval: cleanupInterval,
      scheduler: effectiveScheduler,
      evictionPolicy: evictionPolicy,
      clock: clock,
    );
    container.registerSingleton<CacheAdapter>(
      memoryCache,
      registerLifecycle: _state == ZestLifecycleState.created,
    );
    return memoryCache;
  }

  /// Registers [pool] in [container] with automatic [ZestLifecycle] shutdown
  /// cleanup and returns `this`.
  Zest useDatabase(SqlPool pool) {
    container.registerSingleton<SqlPool>(
      pool,
      registerLifecycle: _state == ZestLifecycleState.created,
    );
    return this;
  }

  /// Runs [action] inside a database transaction using the registered [SqlPool].
  ///
  /// Throws [StateError] if no [SqlPool] has been registered.
  Future<R> runInTransaction<R>(
    Future<R> Function(SqlTransaction tx) action,
  ) {
    final pool = db;
    if (pool == null) {
      throw StateError(
        'No SqlPool registered in ZestContainer. '
        'Register one via app.useDatabase(pool) or app.registerSingleton(pool).',
      );
    }
    return pool.runInTransaction<R>(action);
  }

  /// Configures, registers, and returns an [IsolatePool] managed by this
  /// application's lifecycle.
  IsolatePool useIsolatePool({
    int? workerCount,
    int? maxQueueSize,
    Duration? defaultTimeout,
  }) {
    final pool = IsolatePool(
      workerCount: workerCount,
      maxQueueSize: maxQueueSize,
      defaultTimeout: defaultTimeout,
    );
    container.registerSingleton<IsolatePool>(
      pool,
      registerLifecycle: _state == ZestLifecycleState.created,
    );
    return pool;
  }

  /// Configures, registers, and returns a [CronScheduler] managed by this
  /// application's lifecycle.
  CronScheduler useScheduler({
    DateTime Function()? clock,
    ScheduledJobErrorHandler? onError,
  }) {
    final cronScheduler = CronScheduler(clock: clock, onError: onError);
    container.registerSingleton<CronScheduler>(
      cronScheduler,
      registerLifecycle: _state == ZestLifecycleState.created,
    );
    if (_state == ZestLifecycleState.running) {
      cronScheduler.start();
    }
    return cronScheduler;
  }

  /// Offloads a CPU-intensive [task] with [payload] to the registered
  /// [IsolatePool] (creating and registering a default pool if none is
  /// registered yet).
  Future<R> runInIsolate<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) {
    final pool = container.tryGet<IsolatePool>() ?? useIsolatePool();
    return pool.run<P, R>(task, payload, timeout: timeout);
  }

  /// Alias for [runInIsolate].
  Future<R> runHeavy<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) =>
      runInIsolate<P, R>(task, payload, timeout: timeout);

  /// Creates an isolated [ZestScope] backed by [container].
  ZestScope createScope() => container.createScope();

  /// Attaches a global [middleware] executed across all requests.
  Zest use(ZestMiddleware middleware) {
    router.use(middleware);
    return this;
  }

  /// Registers a DTO `fromJson` factory (and optional [schema]) in [codecs]
  /// so handlers can use `req.bindBody<T>()`.
  Zest registerDto<T extends Object>(
    ZestFromJson<T> fromJson, {
    ZestSchema? schema,
  }) {
    codecs.register<T>(fromJson, schema: schema);
    return this;
  }

  /// Registers an HTTP route for [method] and [path] on [router].
  Zest addRoute(
    String method,
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) {
    router.addRoute(
      method,
      path,
      handler,
      middlewares: middlewares,
      operationId: operationId,
      summary: summary,
      description: description,
      tags: tags,
      requestSchema: requestSchema,
      querySchema: querySchema,
      responseSchema: responseSchema,
      requestSchemaName: requestSchemaName,
      responseSchemaName: responseSchemaName,
      requiresAuth: requiresAuth,
      roles: roles,
      successStatusCode: successStatusCode,
      excludeFromOpenApi: excludeFromOpenApi,
    );
    return this;
  }

  /// Registers an HTTP `GET` route on [router].
  Zest get(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'GET',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `POST` route on [router].
  Zest post(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'POST',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `PUT` route on [router].
  Zest put(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'PUT',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `PATCH` route on [router].
  Zest patch(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'PATCH',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `DELETE` route on [router].
  Zest delete(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'DELETE',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `HEAD` route on [router].
  Zest head(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'HEAD',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `OPTIONS` route on [router].
  Zest options(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'OPTIONS',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers a catch-all method route on [router].
  Zest any(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'ANY',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers a route group under [prefix] on [router] with optional default
  /// OpenAPI [tags], [requiresAuth], and [roles].
  Zest group(
    String prefix,
    void Function(ZestRouteGroup group) configure, {
    List<String> tags = const <String>[],
    bool? requiresAuth,
    List<String> roles = const <String>[],
  }) {
    router.group(
      prefix,
      configure,
      tags: tags,
      requiresAuth: requiresAuth,
      roles: roles,
    );
    return this;
  }

  /// Boots lifecycle hooks (if not already booted) and binds an HTTP server on
  /// [host] and [port] (defaulting to [ZestConfig.host] and [ZestConfig.port]).
  Future<void> listen({
    String? host,
    int? port,
    bool shared = false,
    int maxBodyBytes = ZestRequest.defaultMaxBodyBytes,
  }) async {
    if (_server != null && _server!.isListening) {
      throw StateError('Zest server is already listening.');
    }

    if (_state == ZestLifecycleState.created) {
      await boot();
    } else if (_state != ZestLifecycleState.running) {
      throw StateError('Cannot listen in state "${_state.name}".');
    }

    if (_state != ZestLifecycleState.running) {
      return;
    }

    final httpServer = ZestServer(
      config: config,
      container: container,
      router: router,
      codecs: codecs,
      maxBodyBytes: maxBodyBytes,
      errorFormatter: errorFormatter,
    );
    _server = httpServer;

    try {
      await httpServer.bind(host: host, port: port, shared: shared);
    } catch (error, stackTrace) {
      _server = null;
      await shutdown();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Alias for [boot].
  Future<void> start() => boot();

  /// Initializes all registered [ZestLifecycle] hooks sequentially and attaches
  /// OS signal listeners for zero-downtime graceful shutdown.
  ///
  /// If any hook throws during initialization, already-initialized hooks are
  /// rolled back in reverse order (bounded by [ZestConfig.shutdownTimeout])
  /// before rethrowing the original error.
  Future<void> boot() async {
    if (_state != ZestLifecycleState.created) {
      throw StateError(
        'Cannot boot Zest in state "${_state.name}".',
      );
    }

    _state = ZestLifecycleState.booting;
    _doneCompleter ??= Completer<void>();
    final initLoopCompleter = Completer<void>();
    _initLoopCompleter = initLoopCompleter;

    _attachSignalListeners();

    try {
      optionsRegistry.validateStartup(container);

      final registeredHooks = List<ZestLifecycle>.of(_hooks);
      for (final hook in registeredHooks) {
        if (_shutdownRequested) {
          break;
        }
        await Future<void>.sync(hook.onInit);
        _initializedHooks.add(hook);
      }

      if (_shutdownRequested) {
        if (!initLoopCompleter.isCompleted) {
          initLoopCompleter.complete();
        }
        await shutdown();
        return;
      }

      _state = ZestLifecycleState.running;
      if (!initLoopCompleter.isCompleted) {
        initLoopCompleter.complete();
      }
    } catch (error, stackTrace) {
      _state = ZestLifecycleState.failed;
      if (!initLoopCompleter.isCompleted) {
        initLoopCompleter.complete();
      }
      await _cancelSignalListeners();
      await _runShutdownHooksOnce();
      _completeDone();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Triggers an idempotent graceful shutdown.
  ///
  /// Runs [ZestLifecycle.onShutdown] hooks in reverse registration order,
  /// strictly bounded by [ZestConfig.shutdownTimeout] via [Future.timeout] so
  /// stalled hooks cannot hang process termination.
  Future<void> shutdown() {
    final inFlight = _shutdownFuture;
    if (inFlight != null) {
      return inFlight;
    }

    _shutdownRequested = true;
    final future = _performShutdown();
    _shutdownFuture = future;
    return future;
  }

  Future<void> _performShutdown() async {
    final stopwatch = Stopwatch()..start();

    if (_state == ZestLifecycleState.created) {
      _state = ZestLifecycleState.stopped;
      await _disposeContainerWithTimeout(config.shutdownTimeout, stopwatch);
      _completeDone();
      return;
    }

    if (_state == ZestLifecycleState.stopped ||
        _state == ZestLifecycleState.failed) {
      _completeDone();
      return;
    }

    _state = ZestLifecycleState.shuttingDown;
    await _cancelSignalListeners();

    final server = _server;
    if (server != null) {
      final serverTimedOut = await server.close(
        timeout: config.shutdownTimeout,
      );
      if (serverTimedOut) {
        _shutdownTimedOut = true;
      }
      _server = null;
    }

    final initLoop = _initLoopCompleter;
    if (initLoop != null && !initLoop.isCompleted) {
      await initLoop.future;
    }

    await _runShutdownHooksOnce(stopwatch);

    if (_state != ZestLifecycleState.failed) {
      _state = ZestLifecycleState.stopped;
    }
    _completeDone();
  }

  Future<void> _runShutdownHooksOnce([Stopwatch? stopwatch]) {
    return _shutdownHooksFuture ??= _runShutdownHooks(stopwatch);
  }

  Future<void> _runShutdownHooks([Stopwatch? sharedStopwatch]) async {
    final timeout = config.shutdownTimeout;
    final stopwatch = sharedStopwatch ?? (Stopwatch()..start());

    while (_initializedHooks.isNotEmpty) {
      final hook = _initializedHooks.removeLast();
      final remaining = timeout - stopwatch.elapsed;

      if (remaining <= Duration.zero) {
        _recordTimeout(hook, timeout);
        break;
      }

      final hookFuture = Future<void>.sync(hook.onShutdown);
      // Guard against unhandled async errors if a timed-out hook rejects later.
      unawaited(
        hookFuture.catchError((Object _, StackTrace __) {}),
      );

      try {
        await hookFuture.timeout(remaining);
      } on TimeoutException catch (error, stackTrace) {
        _recordTimeout(
          hook,
          timeout,
          error: error,
          stackTrace: stackTrace,
        );
        break;
      } catch (error, stackTrace) {
        _recordError(hook, error, stackTrace);
      }
    }

    await _disposeContainerWithTimeout(timeout, stopwatch);
  }

  Future<void> _disposeContainerWithTimeout(
    Duration timeout,
    Stopwatch stopwatch,
  ) async {
    final remaining = timeout - stopwatch.elapsed;
    final timedOut = await container.dispose(
      timeout: remaining <= Duration.zero ? Duration.zero : remaining,
      onError: (Object instance, Object error, StackTrace stackTrace) {
        _recordError(_asLifecycleHook(instance), error, stackTrace);
      },
      onTimeout:
          (Object instance, TimeoutException error, StackTrace stackTrace) {
        _recordTimeout(
          _asLifecycleHook(instance),
          timeout,
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    if (timedOut) {
      _shutdownTimedOut = true;
    }
  }

  void _registerLifecycleFromContainer(ZestLifecycle hook) {
    if (_state != ZestLifecycleState.created) {
      throw StateError(
        'Cannot register ZestLifecycle singleton while application is '
        '${_state.name}.',
      );
    }
    if (!_hooks.any((ZestLifecycle existing) => identical(existing, hook))) {
      _hooks.add(hook);
    }
  }

  ZestLifecycle _asLifecycleHook(Object instance) {
    return instance is ZestLifecycle
        ? instance
        : CallbackZestLifecycle(name: '${instance.runtimeType}');
  }

  void _attachSignalListeners() {
    if (!handleSignals) {
      return;
    }
    final streams = _signalStreams ?? _defaultSignalStreams();
    for (final stream in streams) {
      final subscription = stream.listen((_) {
        unawaited(shutdown());
      });
      _signalSubscriptions.add(subscription);
    }
  }

  List<Stream<ProcessSignal>> _defaultSignalStreams() {
    return <Stream<ProcessSignal>>[
      ProcessSignal.sigint.watch(),
      if (!Platform.isWindows) ProcessSignal.sigterm.watch(),
    ];
  }

  Future<void> _cancelSignalListeners() async {
    if (_signalSubscriptions.isEmpty) {
      return;
    }
    final subscriptions = List<StreamSubscription<ProcessSignal>>.of(
      _signalSubscriptions,
    );
    _signalSubscriptions.clear();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
  }

  void _recordTimeout(
    ZestLifecycle hook,
    Duration timeout, {
    TimeoutException? error,
    StackTrace? stackTrace,
  }) {
    _shutdownTimedOut = true;
    _recordError(
      hook,
      error ?? TimeoutException('Shutdown hook timed out.', timeout),
      stackTrace ?? StackTrace.current,
    );
  }

  void _recordError(
    ZestLifecycle hook,
    Object error,
    StackTrace stackTrace,
  ) {
    _shutdownErrors.add(
      ZestLifecycleError(hook: hook, error: error, stackTrace: stackTrace),
    );
    _onError?.call(hook, error, stackTrace);
  }

  void _completeDone() {
    final completer = _doneCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}
