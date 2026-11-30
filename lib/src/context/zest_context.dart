import 'dart:async';

import '../auth/rbac.dart';
import '../core/exceptions.dart';
import '../di/container.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';

/// Mutable per-request context payload propagated asynchronously via Dart
/// [Zone] locals inside [ZestContext].
class ZestContextData {
  /// Creates a [ZestContextData] snapshot.
  ZestContextData({
    String? requestId,
    String? correlationId,
    this.tenantId,
    this.userId,
    this.scope,
    Map<String, Object?>? values,
  })  : requestId = requestId ?? ZestRequest.generateId(),
        _correlationId = correlationId,
        _values = values == null
            ? <String, Object?>{}
            : Map<String, Object?>.of(values);

  /// Unique identifier for the current request or background execution unit.
  final String requestId;

  String? _correlationId;

  /// Distributed trace correlation identifier (defaults to [requestId] when
  /// omitted).
  String get correlationId => _correlationId ?? requestId;

  /// Updates the active [correlationId].
  set correlationId(String value) {
    _correlationId = value;
  }

  /// Active resolved tenant identifier for multi-tenant requests, if any.
  String? tenantId;

  /// Authenticated principal subject ID synced automatically by
  /// `authMiddleware`, if authenticated.
  String? userId;

  /// Per-request isolated [ZestScope] associated with this execution, if any.
  final ZestScope? scope;

  final Map<String, Object?> _values;

  /// Unmodifiable view of custom values stored in this context.
  Map<String, Object?> get values => Map<String, Object?>.unmodifiable(_values);

  /// Returns `true` when [key] exists in the custom context map.
  bool containsKey(String key) => _values.containsKey(key);

  /// Reads a typed custom value stored under [key], or `null` if absent.
  ///
  /// Throws [StateError] if a non-null stored value does not match [T].
  T? getValue<T>(String key) {
    if (!_values.containsKey(key)) {
      return null;
    }
    final raw = _values[key];
    if (raw is! T?) {
      throw StateError(
        'ZestContext value for "$key" has type ${raw.runtimeType}, expected $T.',
      );
    }
    return raw;
  }

  /// Stores a typed [value] under [key] in this context.
  void setValue<T>(String key, T value) {
    _values[key] = value;
  }

  /// Removes [key] from the custom context map.
  void removeValue(String key) {
    _values.remove(key);
  }
}

/// Zone-based ambient request context holder allowing services, repositories,
/// and loggers to access current request metadata anywhere in the async call
/// tree without passing [ZestRequest] explicitly.
abstract final class ZestContext {
  /// Internal [Zone] key storing the active [ZestContextData].
  static const Symbol zoneKey = #zest.context;

  /// Returns the active [ZestContextData] for the current [Zone], or `null`
  /// when running outside a Zest request/context zone.
  static ZestContextData? get current {
    final value = Zone.current[zoneKey];
    return value is ZestContextData ? value : null;
  }

  /// Returns the active [ZestContextData], throwing [InternalServerException]
  /// when invoked outside an active [ZestContext] zone.
  static ZestContextData get requireCurrent {
    final ctx = current;
    if (ctx == null) {
      throw InternalServerException(
        message: 'No active ZestContext found in current Zone.',
        code: 'MISSING_ZEST_CONTEXT',
      );
    }
    return ctx;
  }

  /// Current request ID, or `null` if outside a Zest context.
  static String? get requestId => current?.requestId;

  /// Current correlation ID, or `null` if outside a Zest context.
  static String? get correlationId => current?.correlationId;

  /// Current resolved tenant ID, or `null` if absent or outside a Zest context.
  static String? get tenantId => current?.tenantId;

  /// Current authenticated user ID, or `null` if unauthenticated or outside a
  /// Zest context.
  static String? get userId => current?.userId;

  /// Current request's [ZestScope], or `null` if unavailable.
  static ZestScope? get scope => current?.scope;

  /// Reads a typed custom context value for [key], returning `null` if absent
  /// or outside an active [ZestContext] zone.
  static T? getValue<T>(String key) => current?.getValue<T>(key);

  /// Stores [value] under [key] in the active [ZestContext] zone.
  ///
  /// Throws [InternalServerException] if called outside an active
  /// [ZestContext] zone.
  static void setValue<T>(String key, T value) {
    requireCurrent.setValue<T>(key, value);
  }

  /// Executes [body] inside an isolated [Zone] bound to [data], propagating
  /// [data] safely across all `await` boundaries.
  static Future<R> runWith<R>(
    ZestContextData data,
    FutureOr<R> Function() body,
  ) {
    return runZoned<Future<R>>(
      () => Future<R>.sync(body),
      zoneValues: <Object?, Object?>{zoneKey: data},
    );
  }

  /// Executes synchronous [body] inside an isolated [Zone] bound to [data].
  static R runSyncWith<R>(
    ZestContextData data,
    R Function() body,
  ) {
    return runZoned<R>(
      body,
      zoneValues: <Object?, Object?>{zoneKey: data},
    );
  }
}

/// Ensures incoming requests execute inside an isolated [ZestContext] [Zone]
/// (even when invoking a [ZestRouter] directly outside `ZestServer`), and keeps
/// `userId` synced with authenticated principals.
ZestMiddleware zestContextMiddleware({
  String correlationHeader = 'x-correlation-id',
}) {
  return (ZestRequest request, ZestNext next) async {
    final existing = ZestContext.current;
    if (existing != null) {
      final principalId = request.principal?.id;
      if (principalId != null && existing.userId == null) {
        existing.userId = principalId;
      }
      return next(request);
    }

    final rawCorrelation = request.header(correlationHeader)?.trim();
    final data = ZestContextData(
      requestId: request.requestId,
      correlationId: (rawCorrelation != null && rawCorrelation.isNotEmpty)
          ? rawCorrelation
          : request.requestId,
      userId: request.principal?.id,
      tenantId: request.getValue<String>('tenantId'),
      scope: request.scope,
    );

    return ZestContext.runWith<ZestResponse>(data, () => next(request));
  };
}

/// Resolves the active multi-tenant identifier from [headerName] (or
/// [customResolver]) and binds it onto both [ZestRequest] (`'tenantId'`) and
/// [ZestContext.tenantId].
///
/// Throws [BadRequestException] (`400`) when [required] is `true` and no
/// non-empty tenant identifier could be resolved.
ZestMiddleware tenantResolverMiddleware({
  String headerName = 'x-tenant-id',
  bool required = false,
  String? Function(ZestRequest req)? customResolver,
  String contextKey = 'tenantId',
}) {
  return (ZestRequest request, ZestNext next) async {
    final raw = customResolver != null
        ? customResolver(request)
        : request.header(headerName);
    final resolved = raw?.trim();

    if (resolved == null || resolved.isEmpty) {
      if (required) {
        throw BadRequestException(
          message: 'Missing required tenant identifier.',
          code: 'MISSING_TENANT_ID',
          details: <String, dynamic>{'header': headerName},
        );
      }
      return next(request);
    }

    request.setValue<String>(contextKey, resolved);

    final activeContext = ZestContext.current;
    if (activeContext != null) {
      activeContext.tenantId = resolved;
      return next(request);
    }

    final rawCorrelation = request.header('x-correlation-id')?.trim();
    final data = ZestContextData(
      requestId: request.requestId,
      correlationId: (rawCorrelation != null && rawCorrelation.isNotEmpty)
          ? rawCorrelation
          : request.requestId,
      tenantId: resolved,
      userId: request.principal?.id,
      scope: request.scope,
    );
    return ZestContext.runWith<ZestResponse>(data, () => next(request));
  };
}
