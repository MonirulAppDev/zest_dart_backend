import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';

/// Structured severity levels emitted by [JsonLogger].
enum LogLevel {
  /// Fine-grained diagnostic tracing.
  debug,

  /// Standard operational events and successful HTTP requests.
  info,

  /// Recoverable issues or 4xx client errors.
  warn,

  /// Failures, 5xx HTTP responses, and unhandled exceptions.
  error,
}

/// Zero-reflection single-line JSON structured logger with correlation IDs and
/// automatic redaction of sensitive headers.
class JsonLogger {
  /// Creates a [JsonLogger].
  JsonLogger({
    StringSink? sink,
    this.minimumLevel = LogLevel.info,
    Set<String> redactedHeaders = defaultRedactedHeaders,
    this.serviceName,
    DateTime Function()? clock,
  })  : _sink = sink ?? stdout,
        redactedHeaders = Set<String>.unmodifiable(
          redactedHeaders.map((String h) => h.trim().toLowerCase()),
        ),
        _clock = clock ?? DateTime.now;

  /// Default HTTP header names redacted automatically in structured logs.
  static const Set<String> defaultRedactedHeaders = <String>{
    'authorization',
    'cookie',
    'set-cookie',
    'x-api-key',
    'proxy-authorization',
  };

  /// Replacement text written for sensitive header values.
  static const String redactedValue = '[REDACTED]';

  final StringSink _sink;
  final DateTime Function() _clock;

  /// Lowest severity level written to [_sink].
  final LogLevel minimumLevel;

  /// Lowercase HTTP header names masked with [redactedValue].
  final Set<String> redactedHeaders;

  /// Optional service identifier attached to every log record.
  final String? serviceName;

  /// Writes a structured JSON record for [level] and [message] when enabled by
  /// [minimumLevel].
  void log(
    LogLevel level,
    String message, {
    String? requestId,
    String? method,
    String? path,
    int? statusCode,
    num? durationMs,
    Map<String, Object?>? headers,
    Set<String> extraRedactedHeaders = const <String>{},
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? fields,
  }) {
    if (level.index < minimumLevel.index) {
      return;
    }

    final effectiveRequestId = requestId ?? ZestContext.requestId;
    final effectiveCorrelationId = ZestContext.correlationId;
    final effectiveTenantId = ZestContext.tenantId;
    final effectiveUserId = ZestContext.userId;

    final payload = <String, dynamic>{
      'timestamp': _clock().toUtc().toIso8601String(),
      'level': level.name,
      'message': message,
      if (serviceName != null) 'service': serviceName,
      if (effectiveRequestId != null) 'requestId': effectiveRequestId,
      if (effectiveCorrelationId != null &&
          effectiveCorrelationId != effectiveRequestId)
        'correlationId': effectiveCorrelationId,
      if (effectiveTenantId != null) 'tenantId': effectiveTenantId,
      if (effectiveUserId != null) 'userId': effectiveUserId,
      if (method != null) 'method': method,
      if (path != null) 'path': path,
      if (statusCode != null) 'statusCode': statusCode,
      if (durationMs != null) 'durationMs': durationMs,
      if (headers != null && headers.isNotEmpty)
        'headers': sanitizeHeaders(
          headers,
          extraRedacted: extraRedactedHeaders,
        ),
      if (error != null) 'error': '$error',
      if (stackTrace != null) 'stackTrace': '$stackTrace',
      if (fields != null) ...fields,
    };

    _sink.writeln(jsonEncode(payload, toEncodable: _safeToEncodable));
  }

  /// Emits a [LogLevel.debug] structured log line.
  void debug(
    String message, {
    String? requestId,
    Map<String, Object?>? fields,
  }) {
    log(LogLevel.debug, message, requestId: requestId, fields: fields);
  }

  /// Emits a [LogLevel.info] structured log line.
  void info(
    String message, {
    String? requestId,
    String? method,
    String? path,
    int? statusCode,
    num? durationMs,
    Map<String, Object?>? headers,
    Map<String, Object?>? fields,
  }) {
    log(
      LogLevel.info,
      message,
      requestId: requestId,
      method: method,
      path: path,
      statusCode: statusCode,
      durationMs: durationMs,
      headers: headers,
      fields: fields,
    );
  }

  /// Emits a [LogLevel.warn] structured log line.
  void warn(
    String message, {
    String? requestId,
    String? method,
    String? path,
    int? statusCode,
    num? durationMs,
    Object? error,
    Map<String, Object?>? headers,
    Map<String, Object?>? fields,
  }) {
    log(
      LogLevel.warn,
      message,
      requestId: requestId,
      method: method,
      path: path,
      statusCode: statusCode,
      durationMs: durationMs,
      error: error,
      headers: headers,
      fields: fields,
    );
  }

  /// Emits a [LogLevel.error] structured log line.
  void error(
    String message, {
    String? requestId,
    String? method,
    String? path,
    int? statusCode,
    num? durationMs,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? headers,
    Map<String, Object?>? fields,
  }) {
    log(
      LogLevel.error,
      message,
      requestId: requestId,
      method: method,
      path: path,
      statusCode: statusCode,
      durationMs: durationMs,
      error: error,
      stackTrace: stackTrace,
      headers: headers,
      fields: fields,
    );
  }

  /// Returns a new map with sensitive header values masked as [redactedValue].
  Map<String, Object?> sanitizeHeaders(
    Map<String, Object?> headers, {
    Set<String> extraRedacted = const <String>{},
  }) {
    final normalizedExtra = extraRedacted.isEmpty
        ? const <String>{}
        : extraRedacted.map((String h) => h.trim().toLowerCase()).toSet();
    final sanitized = <String, Object?>{};
    for (final entry in headers.entries) {
      final normalized = entry.key.trim().toLowerCase();
      final isSensitive = redactedHeaders.contains(normalized) ||
          normalizedExtra.contains(normalized);
      sanitized[entry.key] = isSensitive ? redactedValue : entry.value;
    }
    return sanitized;
  }

  static Object? _safeToEncodable(Object? value) => '$value';
}

/// Middleware emitting single-line structured JSON HTTP access/error logs with
/// `requestId` correlation and sensitive header redaction.
ZestMiddleware jsonLoggingMiddleware({
  JsonLogger? logger,
  bool logHeaders = false,
  Set<String> extraRedactedHeaders = const <String>{},
}) {
  final normalizedExtra = Set<String>.unmodifiable(
    extraRedactedHeaders.map((String h) => h.trim().toLowerCase()),
  );
  final defaultLogger = logger ??
      JsonLogger(
        redactedHeaders: <String>{
          ...JsonLogger.defaultRedactedHeaders,
          ...normalizedExtra,
        },
      );

  return (ZestRequest request, ZestNext next) async {
    final activeLogger =
        logger ?? request.scope.tryGet<JsonLogger>() ?? defaultLogger;
    final stopwatch = Stopwatch()..start();

    Map<String, Object?>? capturedHeaders;
    if (logHeaders) {
      final rawMap = <String, Object?>{};
      request.headers.forEach((String name, List<String> values) {
        rawMap[name] = values.length == 1 ? values.first : values.join(', ');
      });
      capturedHeaders = rawMap;
    }

    var statusCode = HttpStatus.internalServerError;
    Object? capturedError;
    StackTrace? capturedStack;

    try {
      final response = await Future<ZestResponse>.sync(() => next(request));
      statusCode = response.statusCode;
      return response;
    } on ZestException catch (exception, stackTrace) {
      statusCode = exception.statusCode;
      capturedError = exception;
      if (statusCode >= 500) {
        capturedStack = stackTrace;
      }
      rethrow;
    } catch (error, stackTrace) {
      capturedError = error;
      capturedStack = stackTrace;
      rethrow;
    } finally {
      stopwatch.stop();
      final level = statusCode >= 500
          ? LogLevel.error
          : statusCode >= 400
              ? LogLevel.warn
              : LogLevel.info;

      activeLogger.log(
        level,
        capturedError == null
            ? 'HTTP request completed'
            : 'HTTP request failed',
        requestId: request.requestId,
        method: request.method,
        path: request.path,
        statusCode: statusCode,
        durationMs: stopwatch.elapsedMilliseconds,
        headers: capturedHeaders,
        extraRedactedHeaders: normalizedExtra,
        error: capturedError,
        stackTrace: capturedStack,
      );
    }
  };
}
