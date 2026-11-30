import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/lifecycle.dart';
import '../core/zest_app.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/server.dart';
import '../middleware/middleware.dart';
import '../validation/dto.dart';

/// Immutable HTTP response snapshot returned by zero-port [ZestTestClient] and
/// `app.request(...)` calls.
class ZestTestResponse {
  /// Creates a [ZestTestResponse].
  ZestTestResponse({
    required this.statusCode,
    required Map<String, List<String>> headers,
    required Uint8List bodyBytes,
  })  : headers = Map<String, List<String>>.unmodifiable(
          headers.map(
            (String k, List<String> v) => MapEntry<String, List<String>>(
              k.toLowerCase(),
              List<String>.unmodifiable(v),
            ),
          ),
        ),
        bodyBytes = Uint8List.fromList(bodyBytes);

  /// HTTP status code returned by the matched route or error handler.
  final int statusCode;

  /// Unmodifiable lowercase-keyed map of response headers.
  final Map<String, List<String>> headers;

  /// Raw UTF-8 or binary response body bytes.
  final Uint8List bodyBytes;

  String? _bodyText;

  /// Decoded UTF-8 response body text.
  String get bodyText =>
      _bodyText ??= utf8.decode(bodyBytes, allowMalformed: true);

  /// Returns the first header value for [name] (case-insensitive), or `null`.
  String? header(String name) {
    final values = headers[name.toLowerCase()];
    if (values == null || values.isEmpty) {
      return null;
    }
    return values.first;
  }

  /// Returns all header values for [name] (case-insensitive).
  List<String> headerValues(String name) =>
      headers[name.toLowerCase()] ?? const <String>[];

  /// Decodes [bodyText] as JSON.
  dynamic json() {
    if (bodyText.trim().isEmpty) {
      throw const FormatException('Response body is empty; expected JSON.');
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

  /// Asserts that [statusCode] equals [expected] and returns `this` fluently.
  ZestTestResponse expectStatus(int expected) {
    if (statusCode != expected) {
      throw AssertionError(
        'Expected HTTP status $expected, but got $statusCode. Body: $bodyText',
      );
    }
    return this;
  }
}

/// Zero-port, in-memory HTTP test driver executing full middleware, routing,
/// DI scope, context propagation, and error formatting pipelines without opening
/// a TCP socket.
class ZestTestClient {
  /// Creates a [ZestTestClient] targeting [app].
  ZestTestClient(
    this.app, {
    this.runLifecycleHooksByDefault = false,
    this.onUnhandledError,
  });

  /// Target [Zest] application under test.
  final Zest app;

  /// Default value for `runLifecycleHooks` when omitted in [request].
  final bool runLifecycleHooksByDefault;

  /// Optional unhandled exception observer for assertions in tests.
  final ZestServerErrorHandler? onUnhandledError;

  ZestNext? _cachedPipeline;
  int _cachedMiddlewareVersion = -1;

  /// Dispatches an in-memory HTTP request against [app] without binding a port.
  Future<ZestTestResponse> request({
    String method = 'GET',
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool? runLifecycleHooks,
    int maxBodyBytes = ZestRequest.defaultMaxBodyBytes,
  }) async {
    final shouldBoot = runLifecycleHooks ?? runLifecycleHooksByDefault;
    if (shouldBoot && app.state == ZestLifecycleState.created) {
      await app.boot();
    }

    final normalizedMethod = method.trim().toUpperCase();
    if (normalizedMethod.isEmpty) {
      throw ArgumentError.value(
        method,
        'method',
        'HTTP method cannot be empty.',
      );
    }

    final uri = _buildTestUri(path, queryParameters);
    final (:bytes, :effectiveHeaders, :contentLength) =
        _encodeBodyAndHeaders(body, headers);

    final httpRequest = _InMemoryHttpRequest(
      method: normalizedMethod,
      uri: uri,
      headers: _InMemoryHttpHeaders(
        initialHeaders: effectiveHeaders,
        defaultContentLength: contentLength,
      ),
      bodyBytes: bytes,
      contentLength: contentLength,
    );

    final scope = app.container.createScope();
    final zestRequest = ZestRequest.fromHttpRequest(
      httpRequest,
      scope: scope,
      codecs: app.codecs,
      maxBodyBytes: maxBodyBytes,
    );

    late Uint8List collectedBody;
    final response = await executeZestPipeline(
      request: zestRequest,
      pipeline: _resolvePipeline(),
      errorFormatter: app.errorFormatter,
      onUnhandledError: onUnhandledError,
      onResponse: (ZestResponse res) async {
        collectedBody = await res.collectBodyBytes();
      },
    );

    return _materializeResponse(response, collectedBody);
  }

  /// Dispatches a `GET` request against [app].
  Future<ZestTestResponse> get(
    String path, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    bool? runLifecycleHooks,
  }) {
    return request(
      method: 'GET',
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Dispatches a `POST` request against [app].
  Future<ZestTestResponse> post(
    String path, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool? runLifecycleHooks,
  }) {
    return request(
      method: 'POST',
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      body: body,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Dispatches a `PUT` request against [app].
  Future<ZestTestResponse> put(
    String path, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool? runLifecycleHooks,
  }) {
    return request(
      method: 'PUT',
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      body: body,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Dispatches a `PATCH` request against [app].
  Future<ZestTestResponse> patch(
    String path, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool? runLifecycleHooks,
  }) {
    return request(
      method: 'PATCH',
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      body: body,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Dispatches a `DELETE` request against [app].
  Future<ZestTestResponse> delete(
    String path, {
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool? runLifecycleHooks,
  }) {
    return request(
      method: 'DELETE',
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      body: body,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Replaces a dependency [T] in `app.container` with [instance] while
  /// snapshotting the previous registration for [resetOverrides].
  ZestTestClient overrideDependency<T extends Object>(
    T instance, {
    String? name,
  }) {
    app.container.overrideWithSnapshot<T>(instance, name: name);
    return this;
  }

  /// Restores all dependencies overridden via [overrideDependency] or
  /// `app.overrideDependency`.
  void resetOverrides() {
    app.container.resetOverrides();
  }

  ZestNext _resolvePipeline() {
    final version = app.router.middlewareVersion;
    if (_cachedPipeline == null || _cachedMiddlewareVersion != version) {
      _cachedMiddlewareVersion = version;
      _cachedPipeline = app.router.composeGlobal((ZestRequest req) {
        return dispatchMatchedRoute(
          request: req,
          router: app.router,
          errorFormatter: app.errorFormatter,
        );
      });
    }
    return _cachedPipeline!;
  }

  static Uri _buildTestUri(String path, Map<String, String>? queryParameters) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    final parsed = Uri.parse(normalizedPath);
    final mergedQuery = <String, List<String>>{
      ...parsed.queryParametersAll,
      if (queryParameters != null)
        for (final entry in queryParameters.entries)
          entry.key: <String>[entry.value],
    };
    return Uri(
      scheme: 'http',
      host: 'localhost',
      path: parsed.path.isEmpty ? '/' : parsed.path,
      queryParameters: mergedQuery.isEmpty ? null : mergedQuery,
    );
  }

  static ({
    Uint8List bytes,
    Map<String, String> effectiveHeaders,
    int contentLength,
  }) _encodeBodyAndHeaders(
    Object? body,
    Map<String, String>? headers,
  ) {
    final normalizedHeaders = <String, String>{};
    var hasContentType = false;
    int? explicitContentLength;

    if (headers != null) {
      for (final entry in headers.entries) {
        final lowerKey = entry.key.toLowerCase();
        normalizedHeaders[lowerKey] = entry.value;
        if (lowerKey == HttpHeaders.contentTypeHeader) {
          hasContentType = true;
        } else if (lowerKey == HttpHeaders.contentLengthHeader) {
          explicitContentLength = int.tryParse(entry.value.trim());
        }
      }
    }

    final Uint8List bytes;
    if (body == null) {
      bytes = Uint8List(0);
    } else if (body is Uint8List) {
      bytes = body;
    } else if (body is List<int>) {
      bytes = Uint8List.fromList(body);
    } else if (body is String) {
      bytes = Uint8List.fromList(utf8.encode(body));
    } else {
      bytes = Uint8List.fromList(
        utf8.encode(jsonEncode(body, toEncodable: zestJsonToEncodable)),
      );
      if (!hasContentType) {
        normalizedHeaders[HttpHeaders.contentTypeHeader] =
            'application/json; charset=utf-8';
      }
    }

    final resolvedLength = explicitContentLength ?? bytes.length;
    normalizedHeaders.putIfAbsent(
      HttpHeaders.contentLengthHeader,
      () => '$resolvedLength',
    );

    return (
      bytes: bytes,
      effectiveHeaders: normalizedHeaders,
      contentLength: resolvedLength,
    );
  }

  static ZestTestResponse _materializeResponse(
    ZestResponse response,
    Uint8List bodyBytes,
  ) {
    final mergedHeaders = <String, List<String>>{
      for (final entry in response.headers.entries)
        entry.key.toLowerCase(): entry.value,
    };
    final contentType = response.contentType;
    if (contentType != null &&
        !mergedHeaders.containsKey(HttpHeaders.contentTypeHeader)) {
      mergedHeaders[HttpHeaders.contentTypeHeader] = <String>[contentType];
    }
    return ZestTestResponse(
      statusCode: response.statusCode,
      headers: mergedHeaders,
      bodyBytes: bodyBytes,
    );
  }
}

/// Zero-port testing and DI override ergonomics directly on [Zest].
extension ZestTestingExtension on Zest {
  /// Returns a [ZestTestClient] bound to this [Zest] application.
  ZestTestClient get testClient => ZestTestClient(this);

  /// Executes an in-memory HTTP request through middlewares, router, error
  /// formatting, and DI scopes without binding an OS TCP socket.
  Future<ZestTestResponse> request({
    String method = 'GET',
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    Object? body,
    bool runLifecycleHooks = false,
  }) {
    return ZestTestClient(this).request(
      method: method,
      path: path,
      headers: headers,
      queryParameters: queryParameters,
      body: body,
      runLifecycleHooks: runLifecycleHooks,
    );
  }

  /// Replaces a dependency [T] in [container] with [instance] for testing while
  /// preserving the previous registration for [resetTestOverrides].
  Zest overrideDependency<T extends Object>(
    T instance, {
    String? name,
  }) {
    container.overrideWithSnapshot<T>(instance, name: name);
    return this;
  }

  /// Restores all dependencies previously overridden via [overrideDependency].
  Zest resetTestOverrides() {
    container.resetOverrides();
    return this;
  }
}

class _InMemoryHttpRequest extends Stream<Uint8List> implements HttpRequest {
  _InMemoryHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required Uint8List bodyBytes,
    required this.contentLength,
  })  : _bodyBytes = bodyBytes,
        requestedUri = uri;

  final Uint8List _bodyBytes;

  @override
  final String method;

  @override
  final Uri uri;

  @override
  final Uri requestedUri;

  @override
  final HttpHeaders headers;

  @override
  final int contentLength;

  @override
  bool persistentConnection = true;

  @override
  String get protocolVersion => '1.1';

  @override
  X509Certificate? get certificate => null;

  @override
  HttpConnectionInfo? get connectionInfo => null;

  @override
  List<Cookie> get cookies {
    final rawCookie = headers.value(HttpHeaders.cookieHeader);
    if (rawCookie == null || rawCookie.trim().isEmpty) {
      return const <Cookie>[];
    }
    return rawCookie
        .split(';')
        .map((String pair) => pair.trim())
        .where((String pair) => pair.contains('='))
        .map((String pair) {
      final idx = pair.indexOf('=');
      return Cookie(
          pair.substring(0, idx).trim(), pair.substring(idx + 1).trim());
    }).toList(growable: false);
  }

  @override
  HttpResponse get response => throw UnsupportedError(
        'Raw HttpResponse is unavailable for in-memory ZestTestClient requests.',
      );

  @override
  HttpSession get session => throw UnsupportedError(
        'HttpSession is unavailable for in-memory ZestTestClient requests.',
      );

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final stream = _bodyBytes.isEmpty
        ? const Stream<Uint8List>.empty()
        : Stream<Uint8List>.value(_bodyBytes);
    return stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

class _InMemoryHttpHeaders implements HttpHeaders {
  _InMemoryHttpHeaders({
    Map<String, String>? initialHeaders,
    int defaultContentLength = -1,
  }) : _defaultContentLength = defaultContentLength {
    if (initialHeaders != null) {
      initialHeaders.forEach(set);
    }
  }

  final Map<String, List<String>> _values = <String, List<String>>{};
  int _defaultContentLength;

  @override
  bool chunkedTransferEncoding = false;

  @override
  bool persistentConnection = true;

  @override
  int get contentLength {
    final raw = value(HttpHeaders.contentLengthHeader);
    if (raw != null) {
      return int.tryParse(raw.trim()) ?? _defaultContentLength;
    }
    return _defaultContentLength;
  }

  @override
  set contentLength(int length) {
    _defaultContentLength = length;
    set(HttpHeaders.contentLengthHeader, '$length');
  }

  @override
  ContentType? get contentType {
    final raw = value(HttpHeaders.contentTypeHeader);
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    return ContentType.parse(raw);
  }

  @override
  set contentType(ContentType? type) {
    if (type == null) {
      removeAll(HttpHeaders.contentTypeHeader);
    } else {
      set(HttpHeaders.contentTypeHeader, '$type');
    }
  }

  @override
  DateTime? get date {
    final raw = value(HttpHeaders.dateHeader);
    return raw == null ? null : HttpDate.parse(raw);
  }

  @override
  set date(DateTime? value) {
    if (value == null) {
      removeAll(HttpHeaders.dateHeader);
    } else {
      set(HttpHeaders.dateHeader, HttpDate.format(value));
    }
  }

  @override
  DateTime? get expires {
    final raw = value(HttpHeaders.expiresHeader);
    return raw == null ? null : HttpDate.parse(raw);
  }

  @override
  set expires(DateTime? value) {
    if (value == null) {
      removeAll(HttpHeaders.expiresHeader);
    } else {
      set(HttpHeaders.expiresHeader, HttpDate.format(value));
    }
  }

  @override
  String? get host {
    final raw = value(HttpHeaders.hostHeader);
    if (raw == null) {
      return null;
    }
    final colon = raw.lastIndexOf(':');
    if (colon <= 0) {
      return raw;
    }
    return raw.substring(0, colon);
  }

  @override
  set host(String? value) {
    if (value == null) {
      removeAll(HttpHeaders.hostHeader);
    } else {
      final currentPort = port;
      set(
        HttpHeaders.hostHeader,
        currentPort == null ? value : '$value:$currentPort',
      );
    }
  }

  @override
  DateTime? get ifModifiedSince {
    final raw = value(HttpHeaders.ifModifiedSinceHeader);
    return raw == null ? null : HttpDate.parse(raw);
  }

  @override
  set ifModifiedSince(DateTime? value) {
    if (value == null) {
      removeAll(HttpHeaders.ifModifiedSinceHeader);
    } else {
      set(HttpHeaders.ifModifiedSinceHeader, HttpDate.format(value));
    }
  }

  @override
  int? get port {
    final raw = value(HttpHeaders.hostHeader);
    if (raw == null) {
      return null;
    }
    final colon = raw.lastIndexOf(':');
    if (colon <= 0 || colon == raw.length - 1) {
      return null;
    }
    return int.tryParse(raw.substring(colon + 1));
  }

  @override
  set port(int? value) {
    final currentHost = host;
    if (currentHost == null) {
      return;
    }
    set(
      HttpHeaders.hostHeader,
      value == null ? currentHost : '$currentHost:$value',
    );
  }

  @override
  List<String>? operator [](String name) {
    final values = _values[name.toLowerCase()];
    return values == null ? null : List<String>.unmodifiable(values);
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    final normalized = name.toLowerCase();
    _values.putIfAbsent(normalized, () => <String>[]).add('$value');
  }

  @override
  void clear() {
    _values.clear();
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    for (final entry in _values.entries) {
      action(entry.key, List<String>.unmodifiable(entry.value));
    }
  }

  @override
  void noFolding(String name) {}

  @override
  void remove(String name, Object value) {
    final normalized = name.toLowerCase();
    final values = _values[normalized];
    if (values == null) {
      return;
    }
    values.remove('$value');
    if (values.isEmpty) {
      _values.remove(normalized);
    }
  }

  @override
  void removeAll(String name) {
    _values.remove(name.toLowerCase());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = <String>['$value'];
  }

  @override
  String? value(String name) {
    final values = _values[name.toLowerCase()];
    if (values == null || values.isEmpty) {
      return null;
    }
    return values.first;
  }
}
