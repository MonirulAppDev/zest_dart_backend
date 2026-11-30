import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import '../cache/cache_store.dart';
import '../core/zest_app.dart';
import '../db/driver.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';

/// Asynchronous or synchronous readiness probe callback.
typedef HealthProbe = FutureOr<HealthProbeResult> Function();

/// Result returned by a single [HealthCheck] probe.
@immutable
class HealthProbeResult {
  /// Creates a [HealthProbeResult].
  const HealthProbeResult({
    required this.healthy,
    this.details,
    this.error,
    this.latency,
    this.metadata,
  });

  /// Convenience factory for a passing check.
  const HealthProbeResult.healthy({
    this.details,
    this.latency,
    this.metadata,
  })  : healthy = true,
        error = null;

  /// Convenience factory for a failing check.
  const HealthProbeResult.unhealthy({
    this.error,
    this.details,
    this.latency,
    this.metadata,
  }) : healthy = false;

  /// Whether this dependency check passed.
  final bool healthy;

  /// Optional human-readable status note.
  final String? details;

  /// Error message recorded when [healthy] is `false`.
  final String? error;

  /// Execution duration measured by [ZestHealthRegistry].
  final Duration? latency;

  /// Optional structured diagnostics.
  final Map<String, dynamic>? metadata;

  /// Returns a copy preserving fields with an updated [latency].
  HealthProbeResult withLatency(Duration duration) {
    return HealthProbeResult(
      healthy: healthy,
      details: details,
      error: error,
      latency: latency ?? duration,
      metadata: metadata,
    );
  }

  /// Serializes this probe result for JSON readiness responses.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'status': healthy ? 'ok' : 'down',
        if (details != null) 'details': details,
        if (error != null) 'error': error,
        if (latency != null) 'latencyMs': latency!.inMilliseconds,
        if (metadata != null) 'metadata': metadata,
      };
}

/// Named readiness check executed by [ZestHealthRegistry].
class HealthCheck {
  /// Creates a [HealthCheck].
  const HealthCheck({
    required this.name,
    required this.probe,
    this.required = true,
    this.timeout = const Duration(seconds: 3),
  });

  /// Creates a database connectivity probe running `SELECT 1` on [pool].
  factory HealthCheck.database(
    SqlPool pool, {
    String name = 'database',
    Duration timeout = const Duration(seconds: 3),
    bool required = true,
  }) {
    return HealthCheck(
      name: name,
      timeout: timeout,
      required: required,
      probe: () async {
        await pool.execute('SELECT 1');
        return const HealthProbeResult.healthy(details: 'connected');
      },
    );
  }

  /// Creates a cache readiness probe verifying [cache] responds cleanly.
  factory HealthCheck.cache(
    CacheAdapter cache, {
    String name = 'cache',
    Duration timeout = const Duration(seconds: 2),
    bool required = true,
  }) {
    return HealthCheck(
      name: name,
      timeout: timeout,
      required: required,
      probe: () async {
        await cache.exists('__zest_health_probe__');
        return const HealthProbeResult.healthy(details: 'reachable');
      },
    );
  }

  /// Unique probe identifier in `/ready` payloads.
  final String name;

  /// Callback executed to verify component readiness.
  final HealthProbe probe;

  /// Whether failure of this check causes `/ready` to return `503`.
  final bool required;

  /// Maximum allowed duration before treating this probe as timed out.
  final Duration timeout;
}

/// Aggregated readiness evaluation produced by [ZestHealthRegistry.evaluateReadiness].
@immutable
class ReadinessReport {
  /// Creates a [ReadinessReport].
  ReadinessReport({
    required this.isReady,
    required this.uptimeSeconds,
    required Map<String, HealthProbeResult> checks,
  }) : checks = Map<String, HealthProbeResult>.unmodifiable(checks);

  /// `true` if every `required` probe succeeded within its timeout.
  final bool isReady;

  /// Process uptime in whole seconds since registry creation.
  final int uptimeSeconds;

  /// Individual probe outcomes keyed by [HealthCheck.name].
  final Map<String, HealthProbeResult> checks;

  /// Serializes this readiness report to JSON (`status: ok | degraded`).
  Map<String, dynamic> toJson() => <String, dynamic>{
        'status': isReady ? 'ok' : 'degraded',
        'uptimeSeconds': uptimeSeconds,
        'checks': checks.map(
          (String key, HealthProbeResult result) =>
              MapEntry<String, dynamic>(key, result.toJson()),
        ),
      };
}

/// Manages liveness state and registered readiness probes (`/health` &
/// `/ready`).
class ZestHealthRegistry {
  /// Creates a [ZestHealthRegistry].
  ZestHealthRegistry({
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _startedAt = _clock();
  }

  final DateTime Function() _clock;
  late final DateTime _startedAt;
  final Map<String, HealthCheck> _checks = <String, HealthCheck>{};

  /// Unmodifiable snapshot of registered [HealthCheck]s.
  List<HealthCheck> get checks =>
      List<HealthCheck>.unmodifiable(_checks.values);

  /// Non-negative uptime in seconds since this registry initialized.
  int get uptimeSeconds {
    final diff = _clock().difference(_startedAt).inSeconds;
    return diff < 0 ? 0 : diff;
  }

  /// Registers or replaces a [HealthCheck].
  void register(HealthCheck check) {
    if (check.name.trim().isEmpty) {
      throw ArgumentError.value(
          check.name, 'name', 'Check name cannot be empty.');
    }
    _checks[check.name] = check;
  }

  /// Convenience helper registering a named [HealthProbe].
  void registerProbe(
    String name,
    HealthProbe probe, {
    bool required = true,
    Duration timeout = const Duration(seconds: 3),
  }) {
    register(
      HealthCheck(
        name: name,
        probe: probe,
        required: required,
        timeout: timeout,
      ),
    );
  }

  /// Removes the check named [name], returning `true` if present.
  bool unregister(String name) => _checks.remove(name) != null;

  /// Builds the fast `/health` liveness response payload.
  Map<String, dynamic> livenessPayload() => <String, dynamic>{
        'status': 'ok',
        'uptimeSeconds': uptimeSeconds,
      };

  /// Evaluates all registered checks concurrently (along with optional [extra]
  /// dynamic checks) and produces a [ReadinessReport].
  Future<ReadinessReport> evaluateReadiness({
    Iterable<HealthCheck> extraChecks = const <HealthCheck>[],
  }) async {
    final effective = <String, HealthCheck>{
      ..._checks,
      for (final extra in extraChecks) extra.name: extra,
    };

    if (effective.isEmpty) {
      return ReadinessReport(
        isReady: true,
        uptimeSeconds: uptimeSeconds,
        checks: const <String, HealthProbeResult>{},
      );
    }

    final results = <String, HealthProbeResult>{};
    var overallReady = true;

    await Future.wait<void>(
      effective.values.map((HealthCheck check) async {
        final outcome = await _runSingleCheck(check);
        results[check.name] = outcome;
        if (check.required && !outcome.healthy) {
          overallReady = false;
        }
      }),
    );

    return ReadinessReport(
      isReady: overallReady,
      uptimeSeconds: uptimeSeconds,
      checks: results,
    );
  }

  Future<HealthProbeResult> _runSingleCheck(HealthCheck check) async {
    final stopwatch = Stopwatch()..start();
    try {
      final result = await Future<HealthProbeResult>.sync(check.probe)
          .timeout(check.timeout);
      stopwatch.stop();
      return result.withLatency(stopwatch.elapsed);
    } on TimeoutException {
      stopwatch.stop();
      return HealthProbeResult.unhealthy(
        error: 'Timed out after ${check.timeout.inMilliseconds}ms.',
        latency: stopwatch.elapsed,
      );
    } catch (error) {
      stopwatch.stop();
      return HealthProbeResult.unhealthy(
        error: '$error',
        latency: stopwatch.elapsed,
      );
    }
  }
}

/// Lightweight in-process HTTP request counter and latency tracker exposed via
/// `/metrics`.
class ZestMetrics {
  int _totalRequests = 0;
  int _activeRequests = 0;
  int _errorCount = 0;
  int _totalLatencyMicroseconds = 0;
  int _minLatencyMicroseconds = 0;
  int _maxLatencyMicroseconds = 0;
  final Map<int, int> _statusCounts = <int, int>{};

  /// Total completed HTTP requests observed.
  int get totalRequests => _totalRequests;

  /// Currently in-flight HTTP requests.
  int get activeRequests => _activeRequests;

  /// Total requests resulting in HTTP `5xx` or unhandled exceptions.
  int get errorCount => _errorCount;

  /// Unmodifiable map of HTTP status codes to response counts.
  Map<int, int> get statusCounts => Map<int, int>.unmodifiable(_statusCounts);

  /// Average request latency in milliseconds (`0.0` if no requests recorded).
  double get avgLatencyMs => _totalRequests == 0
      ? 0.0
      : (_totalLatencyMicroseconds / _totalRequests) / 1000.0;

  /// Minimum observed latency in milliseconds (`0.0` if no requests).
  double get minLatencyMs =>
      _totalRequests == 0 ? 0.0 : _minLatencyMicroseconds / 1000.0;

  /// Maximum observed latency in milliseconds (`0.0` if no requests).
  double get maxLatencyMs =>
      _totalRequests == 0 ? 0.0 : _maxLatencyMicroseconds / 1000.0;

  /// Records a single completed request measurement.
  void recordRequest({
    required int statusCode,
    required int durationMicroseconds,
    bool isError = false,
  }) {
    final safeUs = durationMicroseconds < 0 ? 0 : durationMicroseconds;
    _totalRequests++;
    _statusCounts[statusCode] = (_statusCounts[statusCode] ?? 0) + 1;
    if (isError || statusCode >= 500) {
      _errorCount++;
    }
    _totalLatencyMicroseconds += safeUs;
    if (_totalRequests == 1 || safeUs < _minLatencyMicroseconds) {
      _minLatencyMicroseconds = safeUs;
    }
    if (safeUs > _maxLatencyMicroseconds) {
      _maxLatencyMicroseconds = safeUs;
    }
  }

  /// Resets all counters and latency stats to zero.
  void reset() {
    _totalRequests = 0;
    _activeRequests = 0;
    _errorCount = 0;
    _totalLatencyMicroseconds = 0;
    _minLatencyMicroseconds = 0;
    _maxLatencyMicroseconds = 0;
    _statusCounts.clear();
  }

  /// Returns a [ZestMiddleware] recording request counts, status distribution,
  /// active concurrency, and duration metrics.
  ZestMiddleware middleware() {
    return (ZestRequest request, ZestNext next) async {
      _activeRequests++;
      final stopwatch = Stopwatch()..start();
      var statusCode = HttpStatus.internalServerError;
      var threwUnhandled = false;

      try {
        final response = await Future<ZestResponse>.sync(() => next(request));
        statusCode = response.statusCode;
        return response;
      } catch (error) {
        threwUnhandled = true;
        rethrow;
      } finally {
        stopwatch.stop();
        _activeRequests--;
        recordRequest(
          statusCode: statusCode,
          durationMicroseconds: stopwatch.elapsedMicroseconds,
          isError: threwUnhandled,
        );
      }
    };
  }

  /// Returns a JSON-serializable snapshot of collected metrics.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'totalRequests': _totalRequests,
        'activeRequests': _activeRequests,
        'errorCount': _errorCount,
        'avgLatencyMs': double.parse(avgLatencyMs.toStringAsFixed(3)),
        'minLatencyMs': double.parse(minLatencyMs.toStringAsFixed(3)),
        'maxLatencyMs': double.parse(maxLatencyMs.toStringAsFixed(3)),
        'statusCounts': <String, int>{
          for (final entry in _statusCounts.entries)
            '${entry.key}': entry.value,
        },
      };
}

/// Built-in liveness, readiness, and metrics helpers on [Zest].
extension ZestObservabilityAppExtension on Zest {
  /// Registers liveness (`GET /health`) and readiness (`GET /ready`) endpoints
  /// on this application, automatically wiring any registered [SqlPool] and
  /// [CacheAdapter] probes unless disabled.
  Zest enableHealthEndpoints({
    String livenessPath = '/health',
    String readinessPath = '/ready',
    ZestHealthRegistry? registry,
    bool includeRegisteredDatabase = true,
    bool includeRegisteredCache = true,
    bool excludeFromOpenApi = true,
  }) {
    final healthRegistry = registry ??
        container.tryGet<ZestHealthRegistry>() ??
        ZestHealthRegistry();
    if (!container.isRegistered<ZestHealthRegistry>()) {
      registerSingleton<ZestHealthRegistry>(healthRegistry);
    }

    get(
      livenessPath,
      (ZestRequest req) => ZestResponse.json(healthRegistry.livenessPayload()),
      summary: 'Liveness probe',
      tags: const <String>['System'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    get(
      readinessPath,
      (ZestRequest req) async {
        final existingNames =
            healthRegistry.checks.map((HealthCheck c) => c.name).toSet();
        final dynamicChecks = <HealthCheck>[];

        if (includeRegisteredDatabase &&
            !existingNames.contains('database') &&
            db != null) {
          dynamicChecks.add(HealthCheck.database(db!));
        }
        if (includeRegisteredCache &&
            !existingNames.contains('cache') &&
            cache != null) {
          dynamicChecks.add(HealthCheck.cache(cache!));
        }

        final report = await healthRegistry.evaluateReadiness(
          extraChecks: dynamicChecks,
        );
        return ZestResponse.json(
          report.toJson(),
          statusCode:
              report.isReady ? HttpStatus.ok : HttpStatus.serviceUnavailable,
        );
      },
      summary: 'Readiness probe',
      tags: const <String>['System'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    return this;
  }

  /// Registers [ZestMetrics] in [container], attaches its tracking middleware
  /// (when [attachMiddleware] is `true`), and exposes `GET /metrics`.
  Zest enableMetricsEndpoint({
    String path = '/metrics',
    ZestMetrics? metrics,
    bool attachMiddleware = true,
    bool excludeFromOpenApi = true,
  }) {
    final metricsTracker =
        metrics ?? container.tryGet<ZestMetrics>() ?? ZestMetrics();
    if (!container.isRegistered<ZestMetrics>()) {
      registerSingleton<ZestMetrics>(metricsTracker);
    }
    if (attachMiddleware) {
      use(metricsTracker.middleware());
    }

    get(
      path,
      (ZestRequest req) => ZestResponse.json(metricsTracker.toJson()),
      summary: 'Application request metrics',
      tags: const <String>['System'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    return this;
  }
}
