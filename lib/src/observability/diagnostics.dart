import 'dart:io';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../core/zest_app.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/router.dart';

/// Immutable snapshot of a registered HTTP route exposed by [ZestDiagnostics].
@immutable
class RouteSnapshot {
  /// Creates a [RouteSnapshot].
  RouteSnapshot({
    required this.method,
    required this.path,
    this.routeName,
    this.middlewareCount = 0,
    this.requiresAuth = false,
    List<String> roles = const <String>[],
  }) : roles = List<String>.unmodifiable(roles);

  /// HTTP verb (`GET`, `POST`, etc.).
  final String method;

  /// Normalized route path pattern (for example `'/users/:id'`).
  final String path;

  /// Optional explicit route/operation name (`operationId`).
  final String? routeName;

  /// Number of middlewares attached to this route (route + group layers).
  final int middlewareCount;

  /// Whether this route declares authentication requirements.
  final bool requiresAuth;

  /// Required RBAC roles declared on this route.
  final List<String> roles;

  /// Serializes this route snapshot to JSON.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'method': method,
        'path': path,
        if (routeName != null) 'routeName': routeName,
        'middlewareCount': middlewareCount,
        'requiresAuth': requiresAuth,
        if (roles.isNotEmpty) 'roles': roles,
      };
}

/// Safe runtime diagnostics inspector for a [Zest] application: routes,
/// secret-redacted configuration, DI container lifetimes, and `IsolatePool`
/// statistics.
class ZestDiagnostics {
  /// Creates a [ZestDiagnostics] inspector targeting [app].
  ZestDiagnostics(
    this.app, {
    Set<String> extraSensitiveKeyTerms = const <String>{},
    DateTime Function()? clock,
  })  : extraSensitiveKeyTerms = Set<String>.unmodifiable(
          extraSensitiveKeyTerms
              .map((String term) => term.trim().toLowerCase())
              .where((String term) => term.isNotEmpty),
        ),
        _clock = clock ?? DateTime.now,
        _startedAt = (clock ?? DateTime.now)().toUtc();

  /// Placeholder text masking redacted secret config values.
  static const String redactedValue = '***REDACTED***';

  /// Default case-insensitive substrings identifying sensitive configuration
  /// keys.
  static const Set<String> defaultSensitiveKeyTerms = <String>{
    'password',
    'passwd',
    'secret',
    'token',
    'api_key',
    'apikey',
    'private_key',
    'privatekey',
    'connection_string',
    'connectionstring',
    'dsn',
    'credential',
    'signing_key',
    'auth_key',
    'client_secret',
  };

  /// Target application instance under inspection.
  final Zest app;

  /// Additional caller-supplied sensitive config key substrings to redact.
  final Set<String> extraSensitiveKeyTerms;

  final DateTime Function() _clock;
  final DateTime _startedAt;

  /// Returns an ordered snapshot of all routes registered on `app.router`.
  List<RouteSnapshot> inspectRoutes() {
    final globalCount = app.router.globalMiddlewares.length;
    return List<RouteSnapshot>.unmodifiable(
      app.router.registeredRouteRecords.map(
        (record) => RouteSnapshot(
          method: record.method,
          path: record.path,
          routeName: record.routeName,
          middlewareCount: record.middlewareCount + globalCount,
          requiresAuth: record.requiresAuth,
          roles: record.roles,
        ),
      ),
    );
  }

  /// Returns a sorted copy of loaded `app.config` entries with sensitive keys
  /// redacted (`***REDACTED***`).
  Map<String, String> inspectConfig() {
    final raw = app.config.toMap();
    final sortedKeys = raw.keys.toList()..sort();
    final sanitized = <String, String>{};
    for (final key in sortedKeys) {
      final value = raw[key] ?? '';
      sanitized[key] = _isSensitiveKey(key)
          ? redactedValue
          : _maskEmbeddedUrlCredentials(value);
    }
    return Map<String, String>.unmodifiable(sanitized);
  }

  /// Returns snapshots of DI registrations (`type`, `name`, `lifetime`,
  /// `initialized`).
  List<Map<String, dynamic>> inspectDependencies() {
    return List<Map<String, dynamic>>.unmodifiable(
      app.container.inspectRegistrations().map(
            (entry) => <String, dynamic>{
              'type': '${entry.type}',
              if (entry.name != null) 'name': entry.name,
              'lifetime': entry.lifetime,
              'initialized': entry.initialized,
            },
          ),
    );
  }

  /// Returns a runtime diagnostics summary covering environment, lifecycle
  /// state, platform CPU count, `IsolatePool` stats, and DI registrations.
  Map<String, dynamic> inspectSystem() {
    final now = _clock().toUtc();
    final pool = app.isolatePool;

    return <String, dynamic>{
      'environment': app.config.env.value,
      'isProduction': app.config.isProduction,
      'lifecycleState': app.state.name,
      'uptimeSeconds': now.difference(_startedAt).inSeconds,
      'platform': <String, dynamic>{
        'os': Platform.operatingSystem,
        'processors': Platform.numberOfProcessors,
        'dartVersion': Platform.version.split(' ').first,
      },
      'routeCount': app.router.registeredRouteRecords.length,
      'isolatePool': pool == null
          ? null
          : <String, dynamic>{
              'workerCount': pool.workerCount,
              'isInitialized': pool.isInitialized,
              'isDisposed': pool.isDisposed,
              'activeWorkers': pool.activeWorkers,
              'queuedTasks': pool.queuedTasks,
              'completedTasks': pool.completedTasks,
              'failedTasks': pool.failedTasks,
            },
      'dependencies': inspectDependencies(),
    };
  }

  bool _isSensitiveKey(String key) {
    final lower = key.trim().toLowerCase();
    for (final term in defaultSensitiveKeyTerms) {
      if (lower.contains(term)) {
        return true;
      }
    }
    for (final term in extraSensitiveKeyTerms) {
      if (lower.contains(term)) {
        return true;
      }
    }
    return false;
  }

  static String _maskEmbeddedUrlCredentials(String value) {
    return value.replaceAllMapped(
      RegExp(r'([a-zA-Z][a-zA-Z0-9+.-]*://)([^:@/\s]+):([^@/\s]+)@'),
      (Match m) => '${m.group(1)}${m.group(2)}:$redactedValue@',
    );
  }
}

/// Built-in runtime diagnostics endpoints (`/_zest/routes`, `/_zest/config`,
/// `/_zest/system`) on [Zest].
extension ZestDiagnosticsAppExtension on Zest {
  /// Exposes `<prefix>/routes`, `<prefix>/config`, and `<prefix>/system` for
  /// runtime inspection.
  ///
  /// When `config.isProduction` is `true` and [exposeInProduction] is `false`
  /// (default), requests are blocked with `403 Forbidden`
  /// (`DIAGNOSTICS_DISABLED`).
  Zest enableDiagnosticsEndpoints({
    String prefix = '/_zest',
    bool exposeInProduction = false,
    Set<String> extraSensitiveKeyTerms = const <String>{},
    bool excludeFromOpenApi = true,
  }) {
    final normalizedPrefix = ZestRouter.normalizePath(prefix);
    final diagnostics = container.tryGet<ZestDiagnostics>() ??
        ZestDiagnostics(
          this,
          extraSensitiveKeyTerms: extraSensitiveKeyTerms,
        );
    if (!container.isRegistered<ZestDiagnostics>()) {
      registerSingleton<ZestDiagnostics>(diagnostics);
    }

    Future<ZestResponse> guard(ZestResponse Function() buildResponse) async {
      if (config.isProduction && !exposeInProduction) {
        throw ForbiddenException(
          message: 'Diagnostics endpoints are disabled in production.',
          code: 'DIAGNOSTICS_DISABLED',
        );
      }
      return buildResponse();
    }

    String joinRoute(String suffix) =>
        normalizedPrefix == '/' ? suffix : '$normalizedPrefix$suffix';

    get(
      joinRoute('/routes'),
      (ZestRequest req) => guard(() {
        final routes = diagnostics.inspectRoutes();
        return ZestResponse.json(<String, dynamic>{
          'count': routes.length,
          'routes': routes
              .map((RouteSnapshot r) => r.toJson())
              .toList(growable: false),
        });
      }),
      summary: 'Diagnostics registered routes',
      tags: const <String>['Diagnostics'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    get(
      joinRoute('/config'),
      (ZestRequest req) => guard(
        () => ZestResponse.json(<String, dynamic>{
          'environment': config.env.value,
          'values': diagnostics.inspectConfig(),
        }),
      ),
      summary: 'Diagnostics redacted configuration',
      tags: const <String>['Diagnostics'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    get(
      joinRoute('/system'),
      (ZestRequest req) => guard(
        () => ZestResponse.json(diagnostics.inspectSystem()),
      ),
      summary: 'Diagnostics system and DI snapshot',
      tags: const <String>['Diagnostics'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    return this;
  }
}
