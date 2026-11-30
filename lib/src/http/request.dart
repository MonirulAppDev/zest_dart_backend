import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../cache/cache_store.dart';
import '../concurrency/isolate_pool.dart';
import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../di/container.dart';
import '../validation/dto.dart';
import '../validation/schema.dart';

/// Typed HTTP request wrapper over `dart:io`'s [HttpRequest], providing
/// route path parameters, query helpers, bounded body decoding, and access to
/// the request-scoped [ZestScope].
class ZestRequest {
  /// Creates a [ZestRequest] wrapping [raw] with resolved [scope] and
  /// [pathParameters].
  ZestRequest.fromHttpRequest(
    this.raw, {
    required this.scope,
    ZestCodecRegistry? codecs,
    Map<String, String> pathParameters = const <String, String>{},
    int maxBodyBytes = defaultMaxBodyBytes,
    void Function() Function(FutureOr<void> Function() closer)?
        onTrackRealtimeCloser,
  })  : _codecs = codecs,
        _pathParameters = pathParameters.isEmpty
            ? const <String, String>{}
            : Map<String, String>.unmodifiable(pathParameters),
        _maxBodyBytes = maxBodyBytes,
        _onTrackRealtimeCloser = onTrackRealtimeCloser;

  /// Default maximum request body size (`10 MiB`).
  static const int defaultMaxBodyBytes = 10 * 1024 * 1024;

  /// Context key under which the per-request ID is stored.
  static const String requestIdKey = 'requestId';

  static final Random _idRandom = Random();

  /// Underlying `dart:io` [HttpRequest].
  final HttpRequest raw;

  /// Isolated per-request DI scope.
  final ZestScope scope;

  /// Root [ZestContainer] associated with this request's [scope].
  ZestContainer get container => scope.parent;

  final ZestCodecRegistry? _codecs;
  final void Function() Function(FutureOr<void> Function() closer)?
      _onTrackRealtimeCloser;

  /// Registers a shutdown cleanup hook for a long-lived SSE stream or
  /// WebSocket upgraded from this request, returning an unregister callback.
  @internal
  void Function() trackRealtimeCloser(FutureOr<void> Function() closer) {
    final registrar = _onTrackRealtimeCloser;
    if (registrar == null) {
      return () {};
    }
    return registrar(closer);
  }

  static final RegExp _intQueryPattern = RegExp(r'^-?\d+$');
  static final RegExp _doubleQueryPattern = RegExp(r'^-?\d+\.\d+$');

  Map<String, String> _pathParameters;

  /// Unmodifiable map of extracted route path parameters.
  Map<String, String> get pathParameters => _pathParameters;

  String? _routePattern;

  /// Matched route template pattern (for example `'/users/:id'`), if attached
  /// during routing dispatch.
  String? get routePattern => _routePattern;

  int _maxBodyBytes;

  /// Maximum allowed request body size in bytes for [readBytes] and helpers.
  int get maxBodyBytes => _maxBodyBytes;

  Map<String, Object?>? _context;
  late final String _initialRequestId = _resolveInitialRequestId();

  Future<Uint8List>? _bodyFuture;
  StreamSubscription<Uint8List>? _bodySubscription;
  bool _bodyConsumed = false;

  /// Unique identifier for this request (sourced from `X-Request-Id` header
  /// if provided, or a generated UUID v4 token).
  String get requestId => getValue<String>(requestIdKey) ?? _initialRequestId;

  /// Stores a typed [value] under [key] in this request's per-request context
  /// and mirrors it to any active [ZestContext] zone.
  void setValue<T>(String key, T value) {
    (_context ??= <String, Object?>{})[key] = value;
    final zoneData = ZestContext.current;
    if (zoneData != null) {
      zoneData.setValue<T>(key, value);
      if (key == 'tenantId' && value is String) {
        zoneData.tenantId = value;
      }
    }
  }

  /// Reads a typed context value for [key], or returns `null` if absent.
  T? getValue<T>(String key) {
    final (found, raw) = _findContextRaw(key);
    if (!found || raw == null) {
      return null;
    }
    return _castContextValue<T>(key, raw);
  }

  /// Reads a required typed context value for [key], throwing [StateError] if
  /// not set or of an incompatible type.
  T requireValue<T>(String key) {
    final (found, raw) = _findContextRaw(key);
    if (!found) {
      throw StateError('Missing required request context value for "$key".');
    }
    return _castContextValue<T>(key, raw);
  }

  (bool, Object?) _findContextRaw(String key) {
    final ctx = _context;
    if (ctx != null && ctx.containsKey(key)) {
      return (true, ctx[key]);
    }
    if (key == requestIdKey) {
      return (true, _initialRequestId);
    }
    return (false, null);
  }

  T _castContextValue<T>(String key, Object? value) {
    if (value is! T) {
      throw StateError(
        'Context value for "$key" has type ${value.runtimeType}, '
        'expected $T.',
      );
    }
    return value;
  }

  /// Lowers [maxBodyBytes] to at most [limitBytes] for this request.
  @internal
  void enforceMaxBodyBytes(int limitBytes) {
    RangeError.checkNotNegative(limitBytes, 'limitBytes');
    if (limitBytes < _maxBodyBytes) {
      _maxBodyBytes = limitBytes;
    }
  }

  /// Attaches matched route parameters onto this request after global
  /// middleware routing dispatch.
  @internal
  void attachPathParameters(
    Map<String, String> params, {
    String? routePattern,
  }) {
    _pathParameters = params.isEmpty
        ? const <String, String>{}
        : Map<String, String>.unmodifiable(params);
    if (routePattern != null) {
      _routePattern = routePattern;
    }
  }

  String _resolveInitialRequestId() {
    final incoming = raw.headers.value('x-request-id')?.trim();
    if (incoming != null && incoming.isNotEmpty) {
      return incoming;
    }
    return generateId();
  }

  /// Generates a random UUID v4 identifier for requests, sockets, and channels.
  @internal
  static String generateId() {
    final bytes = Uint8List(16);
    for (var i = 0; i < 16; i += 2) {
      final r = _idRandom.nextInt(0x10000);
      bytes[i] = (r >> 8) & 0xFF;
      bytes[i + 1] = r & 0xFF;
    }
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;

    final sb = StringBuffer();
    for (var i = 0; i < 16; i++) {
      if (i == 4 || i == 6 || i == 8 || i == 10) {
        sb.write('-');
      }
      sb.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Whether the underlying request stream has finished draining.
  bool get isBodyConsumed => _bodyConsumed;

  /// Uppercase HTTP method (for example `'GET'`, `'POST'`).
  String get method => raw.method;

  /// Request URI including path and query string.
  Uri get uri => raw.uri;

  /// Request path component.
  String get path => raw.uri.path;

  /// Incoming request headers.
  HttpHeaders get headers => raw.headers;

  /// Returns the single header value for [name], or `null` if absent.
  String? header(String name) => raw.headers.value(name);

  /// Single-value query parameter map.
  Map<String, String> get queryParameters => raw.uri.queryParameters;

  /// Multi-value query parameter map.
  Map<String, List<String>> get queryParametersAll =>
      raw.uri.queryParametersAll;

  /// Returns the query parameter value for [name], or `null` if absent.
  String? query(String name) => raw.uri.queryParameters[name];

  /// Returns all values for query parameter [name], or an empty list if absent.
  List<String> queryAll(String name) =>
      raw.uri.queryParametersAll[name] ?? const <String>[];

  /// Returns the required path parameter [name].
  ///
  /// Throws [BadRequestException] if the parameter is missing or empty.
  String param(String name) {
    final value = pathParameters[name];
    if (value == null || value.isEmpty) {
      throw BadRequestException(
        message: 'Missing required path parameter "$name".',
        code: 'MISSING_PATH_PARAMETER',
        details: <String, dynamic>{'parameter': name},
      );
    }
    return value;
  }

  /// Returns the path parameter [name], or `null` if absent.
  String? paramOrNull(String name) => pathParameters[name];

  /// Reads and caches the full request body bytes, enforcing [maxBodyBytes].
  ///
  /// Throws a `413` [ZestException] if the payload exceeds [maxBodyBytes].
  Future<Uint8List> readBytes() {
    return _bodyFuture ??= _readBodyBytes();
  }

  /// Decodes the request body as a string using [encoding] (UTF-8 by default).
  ///
  /// Throws [BadRequestException] if decoding fails.
  Future<String> readAsString({Encoding encoding = utf8}) async {
    final bytes = await readBytes();
    try {
      return encoding.decode(bytes);
    } on FormatException catch (error) {
      throw BadRequestException(
        message: 'Invalid ${encoding.name} request body.',
        code: 'INVALID_BODY_ENCODING',
        cause: error,
      );
    }
  }

  /// Parses the request body as a JSON object (`Map<String, dynamic>`).
  ///
  /// Throws [BadRequestException] on empty body, malformed JSON, or non-object
  /// JSON roots.
  Future<Map<String, dynamic>> readJsonObject() async {
    final decoded = await _readDecodedJson();
    if (decoded is! Map<String, dynamic>) {
      throw BadRequestException(
        message: 'Expected a JSON object body.',
        code: 'INVALID_JSON_OBJECT',
      );
    }
    return decoded;
  }

  /// Parses the request body as a JSON array (`List<dynamic>`).
  ///
  /// Throws [BadRequestException] on empty body, malformed JSON, or non-array
  /// JSON roots.
  Future<List<dynamic>> readJsonList() async {
    final decoded = await _readDecodedJson();
    if (decoded is! List<dynamic>) {
      throw BadRequestException(
        message: 'Expected a JSON array body.',
        code: 'INVALID_JSON_ARRAY',
      );
    }
    return decoded;
  }

  /// Validates the JSON object request body directly against [schema],
  /// returning the sanitized map or throwing [ValidationException] (`422`).
  Future<Map<String, dynamic>> validateBody(ZestSchema schema) async {
    final rawMap = await readJsonObject();
    return schema.validateOrThrow(rawMap);
  }

  /// Coerces query parameter strings (integers, finite doubles, booleans) and
  /// validates them against [schema], returning the sanitized map or throwing
  /// [ValidationException] (`422`).
  Map<String, dynamic> validateQuery(ZestSchema schema) {
    final coerced = <String, dynamic>{};
    for (final entry in queryParametersAll.entries) {
      final key = entry.key;
      final values = entry.value;
      final forceString = schema.expectsString(key);
      if (values.length > 1 || schema.expectsList(key)) {
        coerced[key] = values
            .map((String v) => forceString ? v : _coerceQueryScalar(v))
            .toList();
      } else if (values.length == 1) {
        final rawValue = values.first;
        coerced[key] = forceString ? rawValue : _coerceQueryScalar(rawValue);
      }
    }
    return schema.validateOrThrow(coerced);
  }

  /// Parses the JSON object request body, runs optional [schema] (or any
  /// schema registered with the DTO codec), deserializes into [T] via
  /// [ZestCodecRegistry], and validates [T] if it implements
  /// [ZestValidatable].
  ///
  /// Throws [ValidationException] (`422`) on validation failures or
  /// [BadRequestException] (`400`) on malformed JSON.
  Future<T> bindBody<T extends Object>({ZestSchema? schema}) async {
    final registry = _codecs ?? container.tryGet<ZestCodecRegistry>();
    if (registry == null) {
      throw StateError(
        'No ZestCodecRegistry available for bindBody<$T>(). '
        'Register DTOs via app.registerDto<$T>(...).',
      );
    }

    final rawMap = await readJsonObject();
    final effectiveSchema = schema ?? registry.schemaFor<T>();
    final payload = effectiveSchema == null
        ? rawMap
        : effectiveSchema.validateOrThrow(rawMap);

    final T dto;
    try {
      dto = registry.decode<T>(payload);
    } on ValidationException {
      rethrow;
    } on FormatException catch (error) {
      throw BadRequestException(
        message: 'Failed to decode $T: ${error.message}',
        code: 'DTO_DECODE_ERROR',
        cause: error,
      );
    } on TypeError catch (error) {
      throw ValidationException(
        message: 'Invalid payload fields for $T.',
        cause: error,
      );
    }

    if (dto is ZestValidatable) {
      (dto as ZestValidatable).validate().throwIfInvalid();
    }
    return dto;
  }

  static Object _coerceQueryScalar(String raw) {
    final lower = raw.toLowerCase();
    if (lower == 'true') {
      return true;
    }
    if (lower == 'false') {
      return false;
    }
    if (_intQueryPattern.hasMatch(raw)) {
      final parsedInt = int.tryParse(raw);
      if (parsedInt != null) {
        return parsedInt;
      }
    }
    if (_doubleQueryPattern.hasMatch(raw)) {
      final parsedDouble = double.tryParse(raw);
      if (parsedDouble != null && parsedDouble.isFinite) {
        return parsedDouble;
      }
    }
    return raw;
  }

  Future<dynamic> _readDecodedJson() async {
    final body = await readAsString();
    if (body.trim().isEmpty) {
      throw BadRequestException(
        message: 'Request body must not be empty.',
        code: 'EMPTY_JSON_BODY',
      );
    }
    try {
      return jsonDecode(body);
    } on FormatException catch (error) {
      throw BadRequestException(
        message: 'Malformed JSON request body.',
        code: 'INVALID_JSON',
        cause: error,
      );
    }
  }

  Future<Uint8List> _readBodyBytes() {
    final declaredLength = raw.contentLength;
    if (declaredLength > maxBodyBytes) {
      return Future<Uint8List>.error(_payloadTooLarge());
    }

    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;

    _bodySubscription = raw.listen(
      (Uint8List chunk) {
        if (completer.isCompleted) {
          return;
        }
        totalBytes += chunk.length;
        if (totalBytes > maxBodyBytes) {
          // Pause without cancelling yet so the server can flush 413 headers
          // before closing the underlying socket.
          _bodySubscription?.pause();
          completer.completeError(_payloadTooLarge());
          return;
        }
        builder.add(chunk);
      },
      onDone: () {
        _bodyConsumed = true;
        _bodySubscription = null;
        if (!completer.isCompleted) {
          completer.complete(builder.takeBytes());
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _bodySubscription = null;
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
      cancelOnError: true,
    );

    return completer.future;
  }

  /// Offloads a CPU-intensive [task] with [payload] to the [IsolatePool]
  /// registered in [container].
  ///
  /// Throws [StateError] if no [IsolatePool] has been registered.
  Future<R> runInIsolate<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) {
    final pool = container.tryGet<IsolatePool>();
    if (pool == null) {
      throw StateError(
        'No IsolatePool registered in ZestContainer. '
        'Register one via app.registerSingleton(IsolatePool()) or '
        'app.useIsolatePool().',
      );
    }
    return pool.run<P, R>(task, payload, timeout: timeout);
  }

  /// Alias for [runInIsolate].
  Future<R> runHeavy<P, R>(
    IsolateTask<P, R> task,
    P payload, {
    Duration? timeout,
  }) =>
      runInIsolate<P, R>(task, payload, timeout: timeout);

  /// Returns the [CacheAdapter] registered in this request's [scope] or
  /// [container] (checking both `CacheAdapter` and `MemoryCache`), or `null`
  /// if none is registered.
  CacheAdapter? get cache =>
      scope.tryGet<CacheAdapter>() ?? scope.tryGet<MemoryCache>();

  /// Returns a cached value for [key] or runs [loader] once, caches the
  /// loaded result (with optional [ttl]), and coalesces concurrent misses.
  ///
  /// Throws [StateError] if no [CacheAdapter] has been registered.
  Future<T> getOrSetCache<T>(
    String key,
    Future<T> Function() loader, {
    Duration? ttl,
  }) {
    final adapter = cache;
    if (adapter == null) {
      throw StateError(
        'No CacheAdapter registered in ZestContainer. '
        'Register one via app.useCache(MemoryCache()) or '
        'app.registerSingleton<CacheAdapter>(MemoryCache()).',
      );
    }
    return adapter.getOrSet<T>(key, loader, ttl: ttl);
  }

  /// Cancels any paused body stream subscription after the response is sent.
  Future<void> disposeBodySubscription() async {
    final sub = _bodySubscription;
    _bodySubscription = null;
    if (sub != null) {
      await sub.cancel();
    }
  }

  ZestException _payloadTooLarge() {
    return ZestException(
      statusCode: HttpStatus.requestEntityTooLarge,
      code: 'PAYLOAD_TOO_LARGE',
      message:
          'Request body exceeds maximum allowed size of $maxBodyBytes bytes.',
      details: <String, dynamic>{'maxBodyBytes': maxBodyBytes},
    );
  }
}
