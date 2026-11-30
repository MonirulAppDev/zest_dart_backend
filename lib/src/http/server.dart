import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/config.dart';
import '../core/exceptions.dart';
import '../di/container.dart';
import '../errors/problem_details.dart';
import '../middleware/middleware.dart';
import '../validation/dto.dart';
import 'request.dart';
import 'response.dart';
import 'router.dart';

/// Callback invoked when an unhandled exception escapes a route handler or
/// request scope disposal.
typedef ZestServerErrorHandler = void Function(
  Object error,
  StackTrace stackTrace,
);

/// High-throughput HTTP server engine built directly on `dart:io`'s
/// [HttpServer], dispatching through a [ZestRouter] with isolated per-request
/// [ZestScope] lifetimes.
class ZestServer {
  /// Creates a [ZestServer] bound to [config], [container], and [router].
  ZestServer({
    required this.config,
    required this.container,
    required this.router,
    this.codecs,
    this.maxBodyBytes = ZestRequest.defaultMaxBodyBytes,
    this.onUnhandledError,
    ZestErrorFormatter? errorFormatter,
  }) : errorFormatter = errorFormatter ??
            ZestErrorFormatter(isProduction: config.isProduction);

  /// Active server configuration.
  final ZestConfig config;

  /// Root dependency injection container used to spawn per-request scopes.
  final ZestContainer container;

  /// Radix-tree router used to match incoming requests.
  final ZestRouter router;

  /// Optional DTO codec registry passed to incoming [ZestRequest] instances.
  final ZestCodecRegistry? codecs;

  /// Maximum allowed incoming request body size in bytes.
  final int maxBodyBytes;

  /// Optional error observer for unhandled handler or scope disposal failures.
  final ZestServerErrorHandler? onUnhandledError;

  /// Error formatter controlling Zest JSON vs. RFC 9457 Problem Details output.
  final ZestErrorFormatter errorFormatter;

  HttpServer? _httpServer;
  StreamSubscription<HttpRequest>? _subscription;
  Completer<void>? _drainedCompleter;
  ZestNext? _cachedGlobalPipeline;
  int _cachedMiddlewareVersion = -1;
  int _inFlightRequests = 0;
  bool _closing = false;
  final Set<FutureOr<void> Function()> _realtimeClosers =
      <FutureOr<void> Function()>{};

  /// Whether this server is currently bound and accepting connections.
  bool get isListening => _httpServer != null && !_closing;

  /// Bound local [InternetAddress], or throws [StateError] if not bound.
  InternetAddress get address {
    final server = _httpServer;
    if (server == null) {
      throw StateError('ZestServer is not bound.');
    }
    return server.address;
  }

  /// Bound TCP listen port, or throws [StateError] if not bound.
  int get port {
    final server = _httpServer;
    if (server == null) {
      throw StateError('ZestServer is not bound.');
    }
    return server.port;
  }

  /// Binds the underlying `dart:io` [HttpServer] and starts dispatching incoming
  /// requests.
  ///
  /// Set [shared] to `true` when running multiple worker isolates on the same
  /// port.
  Future<void> bind({
    String? host,
    int? port,
    bool shared = false,
  }) async {
    if (_httpServer != null) {
      throw StateError('ZestServer is already bound.');
    }

    final resolvedHost = host ?? config.host;
    final resolvedPort = port ?? config.port;

    final server = await HttpServer.bind(
      resolvedHost,
      resolvedPort,
      shared: shared,
    );

    _closing = false;
    _httpServer = server;
    _subscription = server.listen(
      (HttpRequest request) {
        unawaited(_handleRequest(request));
      },
      onError: (Object error, StackTrace stackTrace) {
        onUnhandledError?.call(error, stackTrace);
      },
    );
  }

  /// Stops accepting new requests, drains in-flight requests up to [timeout],
  /// and closes the underlying [HttpServer].
  ///
  /// Returns `true` if draining in-flight requests timed out before completion.
  Future<bool> close({Duration? timeout}) async {
    final server = _httpServer;
    if (server == null) {
      return false;
    }

    _closing = true;
    var timedOut = false;

    if (_realtimeClosers.isNotEmpty) {
      final closers = List<FutureOr<void> Function()>.of(_realtimeClosers);
      _realtimeClosers.clear();
      await Future.wait<void>(
        closers.map((FutureOr<void> Function() closeFn) {
          return Future<void>.sync(closeFn)
              .catchError((Object _, StackTrace __) {});
        }),
      );
    }

    if (_inFlightRequests > 0) {
      final completer = _drainedCompleter ??= Completer<void>();
      if (timeout != null) {
        try {
          await completer.future.timeout(timeout);
        } on TimeoutException {
          timedOut = true;
        }
      } else {
        await completer.future;
      }
    }

    await _subscription?.cancel();
    _subscription = null;
    await server.close(force: true);
    _httpServer = null;
    return timedOut;
  }

  Future<void> _handleRequest(HttpRequest rawRequest) async {
    if (_closing) {
      final shuttingDown = ZestException(
        statusCode: HttpStatus.serviceUnavailable,
        code: 'SERVICE_UNAVAILABLE',
        message: 'Server is shutting down.',
      );
      await _writeSafeResponse(
        rawRequest.response,
        ZestResponse.rawJson(
          shuttingDown.toJsonString(),
          statusCode: shuttingDown.statusCode,
          headers: const <String, String>{
            HttpHeaders.connectionHeader: 'close',
          },
        ),
      );
      return;
    }

    _inFlightRequests++;
    final scope = container.createScope();
    final request = ZestRequest.fromHttpRequest(
      rawRequest,
      scope: scope,
      codecs: codecs,
      maxBodyBytes: maxBodyBytes,
      onTrackRealtimeCloser: _trackRealtimeCloser,
    );

    try {
      await executeZestPipeline(
        request: request,
        pipeline: _resolveGlobalPipeline(),
        errorFormatter: errorFormatter,
        onUnhandledError: onUnhandledError,
        onResponse: (ZestResponse response) async {
          if (!response.isUpgraded) {
            if (response.statusCode == HttpStatus.requestEntityTooLarge) {
              rawRequest.response.persistentConnection = false;
            }
            await _writeSafeResponse(rawRequest.response, response);
          }
        },
      );
    } finally {
      _inFlightRequests--;
      if (_closing && _inFlightRequests == 0) {
        final completer = _drainedCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
      }
    }
  }

  ZestNext _resolveGlobalPipeline() {
    final version = router.middlewareVersion;
    if (_cachedGlobalPipeline == null || _cachedMiddlewareVersion != version) {
      _cachedMiddlewareVersion = version;
      _cachedGlobalPipeline = router.composeGlobal(_dispatchRoute);
    }
    return _cachedGlobalPipeline!;
  }

  FutureOr<ZestResponse> _dispatchRoute(ZestRequest request) {
    return dispatchMatchedRoute(
      request: request,
      router: router,
      errorFormatter: errorFormatter,
    );
  }

  void Function() _trackRealtimeCloser(FutureOr<void> Function() closer) {
    if (_closing) {
      unawaited(
        Future<void>.sync(closer).catchError((Object _, StackTrace __) {}),
      );
      return () {};
    }
    _realtimeClosers.add(closer);
    return () {
      _realtimeClosers.remove(closer);
    };
  }

  Future<void> _writeSafeResponse(
    HttpResponse httpResponse,
    ZestResponse response,
  ) async {
    try {
      await response.writeTo(httpResponse);
    } catch (_) {
      // Ignore socket write failures if client already disconnected.
    }
  }
}

/// Executes [pipeline] inside an isolated [ZestContext] zone for [request],
/// formatting errors via [errorFormatter], invoking optional [onResponse]
/// before scope teardown, and guaranteeing body/scope cleanup.
@internal
Future<ZestResponse> executeZestPipeline({
  required ZestRequest request,
  required ZestHandler pipeline,
  required ZestErrorFormatter errorFormatter,
  ZestServerErrorHandler? onUnhandledError,
  FutureOr<void> Function(ZestResponse response)? onResponse,
}) async {
  final rawCorrelation = request.header('x-correlation-id')?.trim();
  final zoneContext = ZestContextData(
    requestId: request.requestId,
    correlationId: (rawCorrelation != null && rawCorrelation.isNotEmpty)
        ? rawCorrelation
        : request.requestId,
    scope: request.scope,
  );

  return ZestContext.runWith<ZestResponse>(zoneContext, () async {
    late ZestResponse response;
    try {
      response = await Future<ZestResponse>.sync(() => pipeline(request));
    } on ZestException catch (exception) {
      response = errorFormatter.formatException(
        exception,
        instance: request.path,
      );
    } catch (error, stackTrace) {
      onUnhandledError?.call(error, stackTrace);
      response = errorFormatter.formatUnhandledError(instance: request.path);
    }

    try {
      if (onResponse != null) {
        await Future<void>.sync(() => onResponse(response));
      }
    } finally {
      try {
        await request.disposeBodySubscription();
        await request.scope.disposeScope();
      } catch (error, stackTrace) {
        onUnhandledError?.call(error, stackTrace);
      }
    }
    return response;
  });
}

/// Dispatches [request] against [router] and maps `404`/`405` matches through
/// [errorFormatter].
@internal
FutureOr<ZestResponse> dispatchMatchedRoute({
  required ZestRequest request,
  required ZestRouter router,
  required ZestErrorFormatter errorFormatter,
}) {
  final match = router.match(request.method, request.path);
  switch (match) {
    case RouteMatched(:final handler, :final params, :final routePattern):
      request.attachPathParameters(params, routePattern: routePattern);
      return handler(request);
    case RouteMethodNotAllowed(:final allowedMethods):
      final error = ZestException(
        statusCode: HttpStatus.methodNotAllowed,
        code: 'METHOD_NOT_ALLOWED',
        message: 'Method ${request.method} is not allowed for '
            '${request.path}.',
        details: <String, dynamic>{'allowedMethods': allowedMethods},
      );
      return errorFormatter.formatException(
        error,
        instance: request.path,
        headers: <String, String>{
          HttpHeaders.allowHeader: allowedMethods.join(', '),
        },
      );
    case RouteNotFound():
      return errorFormatter.formatException(
        NotFoundException(
          message: 'Route ${request.method} ${request.path} not found.',
        ),
        instance: request.path,
      );
  }
}
