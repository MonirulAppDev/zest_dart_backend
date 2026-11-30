import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../core/exceptions.dart';
import '../errors/problem_details.dart';
import '../http/request.dart';
import '../http/response.dart';
import 'middleware.dart';

/// Catches synchronous and asynchronous exceptions thrown downstream,
/// converting [ZestException]s directly and unexpected errors into a safe
/// `500 Internal Server Error` response after logging via [onError].
///
/// Honors any registered `ZestErrorFormatter` in `request.container` (for
/// `ErrorFormatMode.problemJson` / production sanitization), unless explicit
/// [errorFormat] or [isProduction] overrides are passed.
ZestMiddleware recoverMiddleware({
  void Function(Object error, StackTrace stackTrace)? onError,
  ErrorFormatMode? errorFormat,
  bool? isProduction,
}) {
  return (ZestRequest request, ZestNext next) async {
    final containerFormatter = request.container.tryGet<ZestErrorFormatter>();
    final formatter = (errorFormat == null &&
            isProduction == null &&
            containerFormatter != null)
        ? containerFormatter
        : ZestErrorFormatter(
            mode: errorFormat ??
                containerFormatter?.mode ??
                ErrorFormatMode.zestJson,
            isProduction:
                isProduction ?? containerFormatter?.isProduction ?? false,
          );
    try {
      return await Future<ZestResponse>.sync(() => next(request));
    } on ZestException catch (exception) {
      return formatter.formatException(exception, instance: request.path);
    } catch (error, stackTrace) {
      if (onError != null) {
        onError(error, stackTrace);
      } else {
        stderr.writeln(
          '[ZEST RECOVER] [${request.requestId}] $error\n$stackTrace',
        );
      }
      return formatter.formatUnhandledError(instance: request.path);
    }
  };
}

/// Logs HTTP method, path, status code, elapsed duration in milliseconds, and
/// `requestId` to [sink] (defaults to `stdout.writeln`).
///
/// Set [jsonFormat] to `true` to emit JSON-encoded structured log lines.
ZestMiddleware loggingMiddleware({
  void Function(String logLine)? sink,
  bool jsonFormat = false,
}) {
  final void Function(String) writeLog =
      sink ?? (String line) => stdout.writeln(line);

  return (ZestRequest request, ZestNext next) async {
    final stopwatch = Stopwatch()..start();
    var statusCode = HttpStatus.internalServerError;

    try {
      final response = await Future<ZestResponse>.sync(() => next(request));
      statusCode = response.statusCode;
      return response;
    } on ZestException catch (exception) {
      statusCode = exception.statusCode;
      rethrow;
    } finally {
      stopwatch.stop();
      final durationMs = stopwatch.elapsedMilliseconds;
      final line = jsonFormat
          ? jsonEncode(<String, dynamic>{
              'requestId': request.requestId,
              'method': request.method,
              'path': request.path,
              'statusCode': statusCode,
              'durationMs': durationMs,
            })
          : '[${request.requestId}] ${request.method} ${request.path} -> '
              '$statusCode (${durationMs}ms)';
      writeLog(line);
    }
  };
}

/// Handles `OPTIONS` CORS preflight requests (`204 No Content`) and attaches
/// standard `Access-Control-*` headers to outgoing responses.
ZestMiddleware corsMiddleware({
  List<String> allowedOrigins = const <String>['*'],
  List<String> allowedMethods = const <String>[
    'GET',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  ],
  List<String> allowedHeaders = const <String>[
    'Origin',
    'Content-Type',
    'Accept',
    'Authorization',
    'X-Requested-With',
    'X-Request-Id',
  ],
  List<String> exposedHeaders = const <String>[],
  bool allowCredentials = false,
  int maxAgeSeconds = 86400,
}) {
  final wildcard = allowedOrigins.contains('*');
  final methodsHeader = allowedMethods.join(', ');
  final headersHeader = allowedHeaders.join(', ');
  final exposedHeader = exposedHeaders.join(', ');
  final maxAgeHeader = '$maxAgeSeconds';

  return (ZestRequest request, ZestNext next) async {
    final requestOrigin = request.header('origin');
    final (String? allowOrigin, bool varyOrigin) = _resolveCorsOrigin(
      requestOrigin: requestOrigin,
      allowedOrigins: allowedOrigins,
      wildcard: wildcard,
      allowCredentials: allowCredentials,
    );

    if (request.method == 'OPTIONS') {
      final preflight = ZestResponse.empty(statusCode: HttpStatus.noContent)
          .setHeader('Access-Control-Allow-Methods', methodsHeader)
          .setHeader('Access-Control-Allow-Headers', headersHeader)
          .setHeader('Access-Control-Max-Age', maxAgeHeader);
      _applyOriginHeaders(
        preflight,
        allowOrigin: allowOrigin,
        varyOrigin: varyOrigin,
        allowCredentials: allowCredentials,
      );
      return preflight;
    }

    final response = await Future<ZestResponse>.sync(() => next(request));
    _applyOriginHeaders(
      response,
      allowOrigin: allowOrigin,
      varyOrigin: varyOrigin,
      allowCredentials: allowCredentials,
    );
    if (exposedHeaders.isNotEmpty && allowOrigin != null) {
      response.setHeader('Access-Control-Expose-Headers', exposedHeader);
    }
    return response;
  };
}

(String?, bool) _resolveCorsOrigin({
  required String? requestOrigin,
  required List<String> allowedOrigins,
  required bool wildcard,
  required bool allowCredentials,
}) {
  if (wildcard) {
    if (allowCredentials && requestOrigin != null) {
      return (requestOrigin, true);
    }
    return ('*', false);
  }
  if (requestOrigin != null && allowedOrigins.contains(requestOrigin)) {
    return (requestOrigin, true);
  }
  return (null, false);
}

void _applyOriginHeaders(
  ZestResponse response, {
  required String? allowOrigin,
  required bool varyOrigin,
  required bool allowCredentials,
}) {
  if (allowOrigin == null) {
    return;
  }
  response.setHeader('Access-Control-Allow-Origin', allowOrigin);
  if (varyOrigin) {
    response.addHeader('Vary', 'Origin');
  }
  if (allowCredentials) {
    response.setHeader('Access-Control-Allow-Credentials', 'true');
  }
}

/// Sliding-window per-client rate limiter middleware.
///
/// Sets `X-RateLimit-Limit`, `X-RateLimit-Remaining`, and `X-RateLimit-Reset`
/// headers on allowed responses, and throws [TooManyRequestsException] (`429`)
/// when [maxRequests] is exceeded within [window].
ZestMiddleware rateLimitMiddleware({
  int maxRequests = 60,
  Duration window = const Duration(minutes: 1),
  String Function(ZestRequest req)? keyResolver,
  DateTime Function()? clock,
}) {
  RangeError.checkValueInInterval(maxRequests, 1, 1 << 30, 'maxRequests');
  if (window <= Duration.zero) {
    throw ArgumentError.value(window, 'window', 'Window must be positive.');
  }

  final windowUs = window.inMicroseconds;
  final buckets = <String, Queue<int>>{};
  final nowClock = clock ?? DateTime.now;
  var opsSincePrune = 0;

  return (ZestRequest request, ZestNext next) async {
    final key = keyResolver?.call(request) ??
        request.raw.connectionInfo?.remoteAddress.address ??
        'unknown';
    final nowUs = nowClock().microsecondsSinceEpoch;
    final cutoffUs = nowUs - windowUs;

    final queue = buckets.putIfAbsent(key, Queue<int>.new);
    while (queue.isNotEmpty && queue.first <= cutoffUs) {
      queue.removeFirst();
    }

    if (++opsSincePrune >= 256 && buckets.length > 256) {
      opsSincePrune = 0;
      buckets.removeWhere((_, Queue<int> q) {
        while (q.isNotEmpty && q.first <= cutoffUs) {
          q.removeFirst();
        }
        return q.isEmpty;
      });
    }

    final oldestUs = queue.isNotEmpty ? queue.first : nowUs;
    final resetUs = oldestUs + windowUs;
    final remainingUs = resetUs - nowUs;
    final resetAfterSeconds = remainingUs <= 0
        ? 1
        : (remainingUs + Duration.microsecondsPerSecond - 1) ~/
            Duration.microsecondsPerSecond;
    final resetEpochSeconds = (resetUs + Duration.microsecondsPerSecond - 1) ~/
        Duration.microsecondsPerSecond;

    if (queue.length >= maxRequests) {
      throw TooManyRequestsException(
        retryAfterSeconds: resetAfterSeconds,
        details: <String, dynamic>{
          'limit': maxRequests,
          'remaining': 0,
          'resetAfterSeconds': resetAfterSeconds,
        },
      );
    }

    queue.addLast(nowUs);
    final remaining = maxRequests - queue.length;

    final response = await Future<ZestResponse>.sync(() => next(request));
    return response
        .setHeader('X-RateLimit-Limit', '$maxRequests')
        .setHeader('X-RateLimit-Remaining', '$remaining')
        .setHeader('X-RateLimit-Reset', '$resetEpochSeconds');
  };
}

/// Rejects request bodies larger than [maxBytes] with a `413` [ZestException]
/// before reading into memory, and caps streaming body reads via
/// [ZestRequest.enforceMaxBodyBytes].
ZestMiddleware bodyLimitMiddleware(int maxBytes) {
  RangeError.checkNotNegative(maxBytes, 'maxBytes');

  return (ZestRequest request, ZestNext next) {
    if (request.raw.contentLength > maxBytes) {
      throw ZestException(
        statusCode: HttpStatus.requestEntityTooLarge,
        code: 'PAYLOAD_TOO_LARGE',
        message:
            'Request body exceeds maximum allowed size of $maxBytes bytes.',
        details: <String, dynamic>{'maxBodyBytes': maxBytes},
      );
    }
    request.enforceMaxBodyBytes(maxBytes);
    return next(request);
  };
}
