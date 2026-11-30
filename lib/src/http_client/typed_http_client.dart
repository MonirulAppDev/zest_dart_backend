import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../di/disposable.dart';
import '../resilience/circuit_breaker.dart';
import '../resilience/retry_policy.dart';
import '../validation/dto.dart';

/// Immutable configuration describing an outbound HTTP request dispatched via
/// [ZestHttpClient].
@immutable
class HttpClientRequestOptions {
  /// Creates [HttpClientRequestOptions].
  HttpClientRequestOptions({
    required this.method,
    required this.pathOrUrl,
    Map<String, String> headers = const <String, String>{},
    Map<String, String> queryParameters = const <String, String>{},
    this.body,
    this.timeout,
    Map<String, Object?> extra = const <String, Object?>{},
  })  : headers = Map<String, String>.unmodifiable(headers),
        queryParameters = Map<String, String>.unmodifiable(queryParameters),
        extra = Map<String, Object?>.unmodifiable(extra);

  /// HTTP verb (`'GET'`, `'POST'`, `'PUT'`, `'PATCH'`, `'DELETE'`).
  final String method;

  /// Relative path (resolved against `ZestHttpClient.baseUrl`) or full URL.
  final String pathOrUrl;

  /// Per-request headers merged over `ZestHttpClient.defaultHeaders`.
  final Map<String, String> headers;

  /// Query string parameters merged onto [pathOrUrl].
  final Map<String, String> queryParameters;

  /// Optional payload (`Uint8List`, `List<int>`, `String`, `ZestSerializable`,
  /// `Map`, `List`, or primitive JSON value).
  final Object? body;

  /// Optional timeout overriding `ZestHttpClient.defaultTimeout`.
  final Duration? timeout;

  /// Custom interceptor metadata map.
  final Map<String, Object?> extra;

  /// Returns a derived copy of this request configuration (commonly used inside
  /// `HttpClientInterceptor.onRequest`).
  HttpClientRequestOptions copyWith({
    String? method,
    String? pathOrUrl,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool clearBody = false,
    Duration? timeout,
    Map<String, Object?>? extra,
  }) {
    return HttpClientRequestOptions(
      method: method ?? this.method,
      pathOrUrl: pathOrUrl ?? this.pathOrUrl,
      headers: headers ?? this.headers,
      queryParameters: queryParameters ?? this.queryParameters,
      body: clearBody ? null : (body ?? this.body),
      timeout: timeout ?? this.timeout,
      extra: extra ?? this.extra,
    );
  }
}

/// Immutable response envelope returned by [ZestHttpClient] and
/// [HttpClientExecutor].
class HttpClientResponseData {
  /// Creates an [HttpClientResponseData].
  HttpClientResponseData({
    required this.statusCode,
    Map<String, List<String>> headers = const <String, List<String>>{},
    Uint8List? bodyBytes,
    required this.uri,
    this.duration = Duration.zero,
  })  : headers = Map<String, List<String>>.unmodifiable(
          headers.map(
            (String k, List<String> v) => MapEntry<String, List<String>>(
              k.toLowerCase(),
              List<String>.unmodifiable(v),
            ),
          ),
        ),
        bodyBytes =
            bodyBytes == null ? Uint8List(0) : Uint8List.fromList(bodyBytes);

  /// Convenience factory constructing a UTF-8 JSON [HttpClientResponseData]
  /// (especially handy in mocked [HttpClientExecutor] tests).
  factory HttpClientResponseData.json(
    Object? payload, {
    int statusCode = HttpStatus.ok,
    Map<String, List<String>> headers = const <String, List<String>>{},
    Uri? uri,
    Duration duration = Duration.zero,
  }) {
    final encoded =
        utf8.encode(jsonEncode(payload, toEncodable: zestJsonToEncodable));
    return HttpClientResponseData(
      statusCode: statusCode,
      headers: <String, List<String>>{
        'content-type': const <String>['application/json; charset=utf-8'],
        ...headers,
      },
      bodyBytes: Uint8List.fromList(encoded),
      uri: uri ?? Uri.parse('http://localhost/'),
      duration: duration,
    );
  }

  /// HTTP response status code.
  final int statusCode;

  /// Lowercase-keyed response headers map.
  final Map<String, List<String>> headers;

  /// Raw response bytes.
  final Uint8List bodyBytes;

  /// Final resolved request URI.
  final Uri uri;

  /// Elapsed round-trip time measured by the transport.
  final Duration duration;

  String? _bodyText;

  /// Decoded UTF-8 response body text.
  String get bodyText =>
      _bodyText ??= utf8.decode(bodyBytes, allowMalformed: true);

  /// Returns `true` for standard `2xx` HTTP success codes.
  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  /// Returns the first header value matching [name] (case-insensitive).
  String? header(String name) {
    final values = headers[name.toLowerCase()];
    if (values == null || values.isEmpty) {
      return null;
    }
    return values.first;
  }

  /// Decodes [bodyText] as JSON.
  Object? json() {
    if (bodyText.trim().isEmpty) {
      throw const FormatException(
          'HTTP response body is empty; expected JSON.');
    }
    return jsonDecode(bodyText);
  }

  /// Decodes [bodyText] as a JSON object (`Map<String, dynamic>`).
  Map<String, dynamic> jsonMap() {
    final decoded = json();
    if (decoded is! Map<String, dynamic>) {
      throw StateError(
        'Expected JSON object response body, got ${decoded.runtimeType}.',
      );
    }
    return decoded;
  }

  /// Decodes [bodyText] as a JSON array (`List<dynamic>`).
  List<dynamic> jsonList() {
    final decoded = json();
    if (decoded is! List<dynamic>) {
      throw StateError(
        'Expected JSON array response body, got ${decoded.runtimeType}.',
      );
    }
    return decoded;
  }
}

/// Exception thrown by [ZestHttpClient] when an HTTP response fails status
/// validation (default: non-`2xx`).
@immutable
class ZestHttpClientException extends ZestException {
  /// Creates a [ZestHttpClientException].
  ZestHttpClientException({
    required super.statusCode,
    required this.uri,
    this.responseBody,
    this.headers,
    super.code = 'HTTP_CLIENT_ERROR',
    required super.message,
    super.cause,
  }) : super(
          details: <String, dynamic>{
            'uri': '$uri',
            if (responseBody != null && responseBody.isNotEmpty)
              'responseBody': responseBody,
          },
        );

  /// Resolved request URI that produced the error status.
  final Uri uri;

  /// Raw response body text, if present.
  final String? responseBody;

  /// Response headers map, if available.
  final Map<String, List<String>>? headers;
}

/// Request/response/error hook intercepted around [ZestHttpClient] calls.
abstract class HttpClientInterceptor {
  /// Creates a [HttpClientInterceptor].
  const HttpClientInterceptor();

  /// Invoked sequentially before executing an outbound HTTP request.
  FutureOr<HttpClientRequestOptions> onRequest(
    HttpClientRequestOptions options,
  ) =>
      options;

  /// Invoked in registration order after receiving a validated response.
  FutureOr<HttpClientResponseData> onResponse(
    HttpClientRequestOptions request,
    HttpClientResponseData response,
  ) =>
      response;

  /// Invoked when request dispatch or status validation fails before
  /// rethrowing.
  FutureOr<void> onError(
    HttpClientRequestOptions request,
    Object error,
    StackTrace stackTrace,
  ) {}
}

/// Built-in interceptor forwarding `X-Request-Id` and `X-Correlation-Id` from
/// the active [ZestContext] zone onto outbound HTTP requests when absent.
class ZestContextCorrelationInterceptor extends HttpClientInterceptor {
  /// Creates a [ZestContextCorrelationInterceptor].
  const ZestContextCorrelationInterceptor({
    this.requestIdHeader = 'x-request-id',
    this.correlationIdHeader = 'x-correlation-id',
  });

  /// Outbound header carrying `ZestContext.requestId`.
  final String requestIdHeader;

  /// Outbound header carrying `ZestContext.correlationId`.
  final String correlationIdHeader;

  @override
  HttpClientRequestOptions onRequest(HttpClientRequestOptions options) {
    final ctx = ZestContext.current;
    if (ctx == null) {
      return options;
    }
    final nextHeaders = Map<String, String>.of(options.headers);
    if (!nextHeaders.containsKey(requestIdHeader)) {
      nextHeaders[requestIdHeader] = ctx.requestId;
    }
    if (!nextHeaders.containsKey(correlationIdHeader)) {
      nextHeaders[correlationIdHeader] = ctx.correlationId;
    }
    return options.copyWith(headers: nextHeaders);
  }
}

/// Injectable outbound HTTP executor used by [ZestHttpClient], defaulting to
/// `dart:io` [HttpClient].
typedef HttpClientExecutor = Future<HttpClientResponseData> Function(
  HttpClientRequestOptions request,
  Uri resolvedUri,
  Uint8List? bodyBytes,
  Duration? timeout,
);

/// Resilient, typed outbound HTTP client supporting interceptors, timeouts,
/// default headers, [RetryPolicy], [CircuitBreaker], and JSON/DTO decoding.
class ZestHttpClient implements Disposable {
  /// Creates a [ZestHttpClient].
  ZestHttpClient({
    this.baseUrl,
    Map<String, String> defaultHeaders = const <String, String>{},
    this.defaultTimeout = const Duration(seconds: 30),
    this.retryPolicy,
    this.circuitBreaker,
    List<HttpClientInterceptor> interceptors = const <HttpClientInterceptor>[],
    this.validateStatus,
    HttpClientExecutor? executor,
  })  : defaultHeaders = Map<String, String>.unmodifiable(<String, String>{
          for (final entry in defaultHeaders.entries)
            entry.key.toLowerCase(): entry.value,
        }),
        _interceptors = List<HttpClientInterceptor>.unmodifiable(interceptors),
        _customExecutor = executor,
        _ownedHttpClient = executor == null ? HttpClient() : null;

  /// Optional base URL prefixed onto relative request paths.
  final String? baseUrl;

  /// Case-normalized default headers attached to every request.
  final Map<String, String> defaultHeaders;

  /// Default per-attempt timeout unless overridden per request.
  final Duration? defaultTimeout;

  /// Optional transient failure retry policy wrapping outbound attempts.
  final RetryPolicy? retryPolicy;

  /// Optional circuit breaker guarding downstream availability.
  final CircuitBreaker? circuitBreaker;

  /// Optional status code predicate (defaults to `200 <= statusCode < 300`).
  final bool Function(int statusCode)? validateStatus;

  final List<HttpClientInterceptor> _interceptors;
  final HttpClientExecutor? _customExecutor;
  final HttpClient? _ownedHttpClient;

  /// Dispatches a `GET` request.
  Future<HttpClientResponseData> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
  }) {
    return send(
      HttpClientRequestOptions(
        method: 'GET',
        pathOrUrl: path,
        queryParameters: query ?? const <String, String>{},
        headers: headers ?? const <String, String>{},
        timeout: timeout,
      ),
    );
  }

  /// Dispatches a `POST` request.
  Future<HttpClientResponseData> post(
    String path, {
    Object? body,
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
  }) {
    return send(
      HttpClientRequestOptions(
        method: 'POST',
        pathOrUrl: path,
        body: body,
        queryParameters: query ?? const <String, String>{},
        headers: headers ?? const <String, String>{},
        timeout: timeout,
      ),
    );
  }

  /// Dispatches a `PUT` request.
  Future<HttpClientResponseData> put(
    String path, {
    Object? body,
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
  }) {
    return send(
      HttpClientRequestOptions(
        method: 'PUT',
        pathOrUrl: path,
        body: body,
        queryParameters: query ?? const <String, String>{},
        headers: headers ?? const <String, String>{},
        timeout: timeout,
      ),
    );
  }

  /// Dispatches a `PATCH` request.
  Future<HttpClientResponseData> patch(
    String path, {
    Object? body,
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
  }) {
    return send(
      HttpClientRequestOptions(
        method: 'PATCH',
        pathOrUrl: path,
        body: body,
        queryParameters: query ?? const <String, String>{},
        headers: headers ?? const <String, String>{},
        timeout: timeout,
      ),
    );
  }

  /// Dispatches a `DELETE` request.
  Future<HttpClientResponseData> delete(
    String path, {
    Object? body,
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
  }) {
    return send(
      HttpClientRequestOptions(
        method: 'DELETE',
        pathOrUrl: path,
        body: body,
        queryParameters: query ?? const <String, String>{},
        headers: headers ?? const <String, String>{},
        timeout: timeout,
      ),
    );
  }

  /// Issues a `GET` request requesting JSON and decodes the parsed payload into
  /// [T] via [decode].
  Future<T> getJson<T>(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    required T Function(Object? json) decode,
  }) async {
    final res = await get(
      path,
      query: query,
      headers: <String, String>{
        'accept': 'application/json',
        if (headers != null) ...headers,
      },
      timeout: timeout,
    );
    return decode(res.json());
  }

  /// Issues a JSON `POST` request encoding [body] (via [encode],
  /// [ZestSerializable.toJson], or JSON primitives) and decodes the response
  /// into [R] via [decode].
  Future<R> postJson<T, R>(
    String path, {
    required T body,
    Object? Function(T body)? encode,
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    required R Function(Object? json) decode,
  }) async {
    final encodedBody = encode != null
        ? encode(body)
        : (body is ZestSerializable ? body.toJson() : body);
    final res = await post(
      path,
      body: encodedBody,
      query: query,
      headers: <String, String>{
        'accept': 'application/json',
        if (headers != null) ...headers,
      },
      timeout: timeout,
    );
    return decode(res.json());
  }

  /// Executes an outbound request defined by [options], running interceptors,
  /// retries, circuit breaking, and status validation.
  Future<HttpClientResponseData> send(HttpClientRequestOptions options) async {
    final mergedHeaders = <String, String>{
      ...defaultHeaders,
      for (final entry in options.headers.entries)
        entry.key.toLowerCase(): entry.value,
    };

    var currentRequest = options.copyWith(
      method: options.method.trim().toUpperCase(),
      headers: mergedHeaders,
      timeout: options.timeout ?? defaultTimeout,
    );

    try {
      for (final interceptor in _interceptors) {
        currentRequest = await Future<HttpClientRequestOptions>.sync(
          () => interceptor.onRequest(currentRequest),
        );
      }

      final resolvedUri = _resolveUri(
        baseUrl: baseUrl,
        pathOrUrl: currentRequest.pathOrUrl,
        queryParameters: currentRequest.queryParameters,
      );
      final (:bytes, :headersWithContentType) = _encodeBodyAndHeaders(
        currentRequest.body,
        currentRequest.headers,
      );
      currentRequest = currentRequest.copyWith(headers: headersWithContentType);

      var response = await _executeResilient(
        currentRequest,
        resolvedUri,
        bytes,
        currentRequest.timeout,
      );

      for (final interceptor in _interceptors) {
        response = await Future<HttpClientResponseData>.sync(
          () => interceptor.onResponse(currentRequest, response),
        );
      }
      return response;
    } catch (error, stackTrace) {
      for (final interceptor in _interceptors) {
        await Future<void>.sync(
          () => interceptor.onError(currentRequest, error, stackTrace),
        );
      }
      rethrow;
    }
  }

  Future<HttpClientResponseData> _executeResilient(
    HttpClientRequestOptions request,
    Uri resolvedUri,
    Uint8List? bodyBytes,
    Duration? timeout,
  ) {
    Future<HttpClientResponseData> singleAttempt() async {
      final response = await _dispatchSingleAttempt(
        request,
        resolvedUri,
        bodyBytes,
        timeout,
      );
      final isAllowed = validateStatus ?? _defaultValidateStatus;
      if (!isAllowed(response.statusCode)) {
        throw ZestHttpClientException(
          statusCode: response.statusCode,
          uri: response.uri,
          responseBody: response.bodyText,
          headers: response.headers,
          message: 'HTTP ${request.method} ${response.uri} failed with '
              'status ${response.statusCode}.',
        );
      }
      return response;
    }

    Future<HttpClientResponseData> runWithRetry() {
      final policy = retryPolicy;
      if (policy == null) {
        return singleAttempt();
      }
      return policy.execute<HttpClientResponseData>(singleAttempt);
    }

    final breaker = circuitBreaker;
    if (breaker == null) {
      return runWithRetry();
    }
    return breaker.execute<HttpClientResponseData>(runWithRetry);
  }

  Future<HttpClientResponseData> _dispatchSingleAttempt(
    HttpClientRequestOptions request,
    Uri resolvedUri,
    Uint8List? bodyBytes,
    Duration? timeout,
  ) async {
    final custom = _customExecutor;
    if (custom != null) {
      final future = custom(request, resolvedUri, bodyBytes, timeout);
      return timeout == null ? await future : await future.timeout(timeout);
    }
    return _defaultDartIoExecutor(request, resolvedUri, bodyBytes, timeout);
  }

  Future<HttpClientResponseData> _defaultDartIoExecutor(
    HttpClientRequestOptions request,
    Uri resolvedUri,
    Uint8List? bodyBytes,
    Duration? timeout,
  ) async {
    final client = _ownedHttpClient!;
    final stopwatch = Stopwatch()..start();

    Future<HttpClientResponseData> perform() async {
      final httpRequest = await client.openUrl(request.method, resolvedUri);
      request.headers.forEach(httpRequest.headers.set);
      if (bodyBytes != null && bodyBytes.isNotEmpty) {
        httpRequest.contentLength = bodyBytes.length;
        httpRequest.add(bodyBytes);
      }
      final httpResponse = await httpRequest.close();
      final builder = BytesBuilder(copy: false);
      await for (final chunk in httpResponse) {
        builder.add(chunk);
      }
      final respHeaders = <String, List<String>>{};
      httpResponse.headers.forEach((String name, List<String> values) {
        respHeaders[name.toLowerCase()] = List<String>.unmodifiable(values);
      });
      stopwatch.stop();
      return HttpClientResponseData(
        statusCode: httpResponse.statusCode,
        headers: respHeaders,
        bodyBytes: builder.takeBytes(),
        uri: resolvedUri,
        duration: stopwatch.elapsed,
      );
    }

    return timeout == null ? await perform() : await perform().timeout(timeout);
  }

  @override
  void dispose() {
    _ownedHttpClient?.close(force: true);
  }

  static bool _defaultValidateStatus(int statusCode) =>
      statusCode >= 200 && statusCode < 300;

  static Uri _resolveUri({
    required String? baseUrl,
    required String pathOrUrl,
    required Map<String, String> queryParameters,
  }) {
    final rawTarget = Uri.parse(pathOrUrl);
    final Uri combined;

    if (rawTarget.hasScheme) {
      combined = rawTarget;
    } else if (baseUrl != null && baseUrl.trim().isNotEmpty) {
      final base = Uri.parse(baseUrl.trim());
      final baseSegments =
          base.pathSegments.where((String s) => s.isNotEmpty).toList();
      final relSegments =
          rawTarget.pathSegments.where((String s) => s.isNotEmpty).toList();
      combined = base.replace(
        pathSegments: <String>[...baseSegments, ...relSegments],
        queryParameters: rawTarget.queryParametersAll.isEmpty &&
                base.queryParametersAll.isEmpty
            ? null
            : <String, List<String>>{
                ...base.queryParametersAll,
                ...rawTarget.queryParametersAll,
              },
      );
    } else {
      combined = rawTarget;
    }

    if (queryParameters.isEmpty) {
      return combined;
    }

    final mergedQuery = <String, List<String>>{
      ...combined.queryParametersAll,
      for (final entry in queryParameters.entries)
        entry.key: <String>[entry.value],
    };
    return combined.replace(queryParameters: mergedQuery);
  }

  static ({Uint8List? bytes, Map<String, String> headersWithContentType})
      _encodeBodyAndHeaders(
    Object? body,
    Map<String, String> headers,
  ) {
    if (body == null) {
      return (bytes: null, headersWithContentType: headers);
    }

    final normalizedHeaders = Map<String, String>.of(headers);
    final hasContentType =
        normalizedHeaders.containsKey(HttpHeaders.contentTypeHeader);

    final Uint8List bytes;
    if (body is Uint8List) {
      bytes = body;
    } else if (body is List<int>) {
      bytes = Uint8List.fromList(body);
    } else if (body is String) {
      bytes = Uint8List.fromList(utf8.encode(body));
      if (!hasContentType) {
        normalizedHeaders[HttpHeaders.contentTypeHeader] =
            'text/plain; charset=utf-8';
      }
    } else {
      bytes = Uint8List.fromList(
        utf8.encode(jsonEncode(body, toEncodable: zestJsonToEncodable)),
      );
      if (!hasContentType) {
        normalizedHeaders[HttpHeaders.contentTypeHeader] =
            'application/json; charset=utf-8';
      }
    }

    return (
      bytes: bytes,
      headersWithContentType:
          Map<String, String>.unmodifiable(normalizedHeaders),
    );
  }
}
