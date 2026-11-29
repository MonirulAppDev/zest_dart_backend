import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../http/request.dart';
import '../http/response.dart';
import 'middleware.dart';

/// Handler signature compatible with `shelf`-style middleware pipelines.
typedef ShelfHandler = FutureOr<ShelfBridgeResponse> Function(
  ShelfBridgeRequest request,
);

/// Middleware signature matching `package:shelf`'s
/// `Handler Function(Handler innerHandler)` contract without requiring
/// `package:shelf` as a runtime dependency.
typedef ShelfMiddleware = ShelfHandler Function(ShelfHandler innerHandler);

/// Lightweight `shelf`-compatible request view over a [ZestRequest].
class ShelfBridgeRequest {
  /// Creates a [ShelfBridgeRequest].
  ShelfBridgeRequest({
    required this.method,
    required this.requestedUri,
    Uri? url,
    Map<String, List<String>> headersAll = const <String, List<String>>{},
    Map<String, Object?> context = const <String, Object?>{},
    Stream<List<int>> Function()? bodyReader,
  })  : url = url ??
            Uri(
              path: requestedUri.path,
              query: requestedUri.hasQuery ? requestedUri.query : null,
            ),
        headersAll = _freezeHeaders(headersAll),
        headers = _flattenHeaders(headersAll),
        context = Map<String, Object?>.unmodifiable(context),
        _bodyReader = bodyReader;

  /// HTTP method name.
  final String method;

  /// Full requested URI.
  final Uri requestedUri;

  /// Relative request URL (path + optional query).
  final Uri url;

  /// Flattened single-value HTTP header map (comma-joined for multi-values).
  final Map<String, String> headers;

  /// Multi-value HTTP header map keyed by lowercase header name.
  final Map<String, List<String>> headersAll;

  /// Immutable per-request context map.
  final Map<String, Object?> context;

  final Stream<List<int>> Function()? _bodyReader;

  /// Returns a stream of the request body bytes.
  Stream<List<int>> read() {
    final reader = _bodyReader;
    return reader == null ? const Stream<List<int>>.empty() : reader();
  }

  /// Reads the request body decoded using [encoding] (UTF-8 by default).
  Future<String> readAsString([Encoding encoding = utf8]) {
    return encoding.decodeStream(read());
  }

  /// Returns a new [ShelfBridgeRequest] merging [headers] and [context].
  ShelfBridgeRequest change({
    Map<String, Object?>? headers,
    Map<String, Object?>? context,
  }) {
    final mergedHeaders = _mergeHeaders(headersAll, headers);
    final mergedContext = context == null
        ? this.context
        : <String, Object?>{...this.context, ...context};

    return ShelfBridgeRequest(
      method: method,
      requestedUri: requestedUri,
      url: url,
      headersAll: mergedHeaders,
      context: mergedContext,
      bodyReader: _bodyReader,
    );
  }
}

/// Lightweight `shelf`-compatible response model bridged back into
/// [ZestResponse].
class ShelfBridgeResponse {
  /// Creates a [ShelfBridgeResponse] with [statusCode], optional [body],
  /// [headers], [encoding], and [context].
  factory ShelfBridgeResponse(
    int statusCode, {
    Object? body,
    Map<String, Object>? headers,
    Encoding? encoding,
    Map<String, Object?>? context,
  }) {
    final normalizedHeaders = _mergeHeaders(
      const <String, List<String>>{},
      headers,
    );

    Uint8List? bufferedBytes;
    Stream<List<int>>? streamBody;

    if (body is String) {
      final enc = encoding ?? utf8;
      bufferedBytes = Uint8List.fromList(enc.encode(body));
      normalizedHeaders.putIfAbsent(
        HttpHeaders.contentTypeHeader,
        () => <String>['text/plain; charset=${enc.name}'],
      );
    } else if (body is Uint8List) {
      bufferedBytes = body;
    } else if (body is List<int>) {
      bufferedBytes = Uint8List.fromList(body);
    } else if (body is Stream<List<int>>) {
      streamBody = body;
    } else if (body != null) {
      throw ArgumentError.value(
        body,
        'body',
        'Supported shelf response bodies are String, List<int>, Stream<List<int>>, or null.',
      );
    }

    return ShelfBridgeResponse._(
      statusCode: statusCode,
      headersAll: normalizedHeaders,
      context: context ?? const <String, Object?>{},
      bodyBytes: bufferedBytes,
      bodyStream: streamBody,
    );
  }

  /// Convenience `200 OK` response.
  factory ShelfBridgeResponse.ok(
    Object? body, {
    Map<String, Object>? headers,
    Encoding? encoding,
    Map<String, Object?>? context,
  }) {
    return ShelfBridgeResponse(
      HttpStatus.ok,
      body: body,
      headers: headers,
      encoding: encoding,
      context: context,
    );
  }

  /// Convenience `404 Not Found` response.
  factory ShelfBridgeResponse.notFound(
    Object? body, {
    Map<String, Object>? headers,
    Encoding? encoding,
    Map<String, Object?>? context,
  }) {
    return ShelfBridgeResponse(
      HttpStatus.notFound,
      body: body ?? 'Not Found',
      headers: headers,
      encoding: encoding,
      context: context,
    );
  }

  /// Convenience `403 Forbidden` response.
  factory ShelfBridgeResponse.forbidden(
    Object? body, {
    Map<String, Object>? headers,
    Encoding? encoding,
    Map<String, Object?>? context,
  }) {
    return ShelfBridgeResponse(
      HttpStatus.forbidden,
      body: body ?? 'Forbidden',
      headers: headers,
      encoding: encoding,
      context: context,
    );
  }

  /// Convenience `500 Internal Server Error` response.
  factory ShelfBridgeResponse.internalServerError({
    Object? body,
    Map<String, Object>? headers,
    Encoding? encoding,
    Map<String, Object?>? context,
  }) {
    return ShelfBridgeResponse(
      HttpStatus.internalServerError,
      body: body ?? 'Internal Server Error',
      headers: headers,
      encoding: encoding,
      context: context,
    );
  }

  ShelfBridgeResponse._({
    required this.statusCode,
    required Map<String, List<String>> headersAll,
    required Map<String, Object?> context,
    Uint8List? bodyBytes,
    Stream<List<int>>? bodyStream,
  })  : headersAll = _freezeHeaders(headersAll),
        headers = _flattenHeaders(headersAll),
        context = Map<String, Object?>.unmodifiable(context),
        _bodyBytes = bodyBytes,
        _bodyStream = bodyStream;

  /// HTTP status code.
  final int statusCode;

  /// Flattened single-value HTTP header map.
  final Map<String, String> headers;

  /// Multi-value HTTP header map keyed by lowercase header name.
  final Map<String, List<String>> headersAll;

  /// Immutable response context metadata.
  final Map<String, Object?> context;

  final Uint8List? _bodyBytes;
  final Stream<List<int>>? _bodyStream;

  /// Returns a stream of the response body bytes.
  Stream<List<int>> read() {
    final bytes = _bodyBytes;
    if (bytes != null) {
      return bytes.isEmpty
          ? const Stream<List<int>>.empty()
          : Stream<List<int>>.value(bytes);
    }
    return _bodyStream ?? const Stream<List<int>>.empty();
  }

  /// Decodes the response body as a string using [encoding] (UTF-8 default).
  Future<String> readAsString([Encoding encoding = utf8]) {
    final bytes = _bodyBytes;
    if (bytes != null) {
      return Future<String>.value(encoding.decode(bytes));
    }
    return encoding.decodeStream(read());
  }

  /// Returns a new [ShelfBridgeResponse] with merged [headers], [context], or
  /// replaced [body].
  ShelfBridgeResponse change({
    Map<String, Object?>? headers,
    Map<String, Object?>? context,
    Object? body,
  }) {
    final mergedHeaders = _mergeHeaders(headersAll, headers);
    final mergedContext = context == null
        ? this.context
        : <String, Object?>{...this.context, ...context};

    if (body != null) {
      return ShelfBridgeResponse(
        statusCode,
        body: body,
        headers: mergedHeaders.map(
          (String k, List<String> v) => MapEntry<String, Object>(k, v),
        ),
        context: mergedContext,
      );
    }

    return ShelfBridgeResponse._(
      statusCode: statusCode,
      headersAll: mergedHeaders,
      context: mergedContext,
      bodyBytes: _bodyBytes,
      bodyStream: _bodyStream,
    );
  }

  ZestResponse _toZestResponse() {
    final contentType = headers[HttpHeaders.contentTypeHeader];
    final ZestResponse zestResponse;

    if (_bodyStream != null) {
      zestResponse = ZestResponse.stream(
        _bodyStream,
        statusCode: statusCode,
        contentType: contentType ?? 'application/octet-stream',
      );
    } else if (_bodyBytes != null && _bodyBytes.isNotEmpty) {
      zestResponse = ZestResponse.bytes(
        _bodyBytes,
        statusCode: statusCode,
        contentType: contentType ?? 'application/octet-stream',
      );
    } else {
      zestResponse = ZestResponse.empty(statusCode: statusCode);
    }

    for (final entry in headersAll.entries) {
      for (final value in entry.value) {
        zestResponse.addHeader(entry.key, value);
      }
    }
    return zestResponse;
  }
}

/// Adapts a `shelf`-style [middleware] (`Handler Function(Handler)`) into a
/// native [ZestMiddleware] with zero runtime dependency on `package:shelf`.
ZestMiddleware fromShelfMiddleware(ShelfMiddleware middleware) {
  return (ZestRequest request, ZestNext next) async {
    final initialHeaders = <String, List<String>>{};
    request.headers.forEach((String name, List<String> values) {
      initialHeaders[name.toLowerCase()] = List<String>.of(values);
    });

    final shelfRequest = ShelfBridgeRequest(
      method: request.method,
      requestedUri: request.uri,
      headersAll: initialHeaders,
      context: <String, Object?>{
        ZestRequest.requestIdKey: request.requestId,
      },
      bodyReader: () => Stream<List<int>>.fromFuture(request.readBytes()),
    );

    final wrapped = middleware((ShelfBridgeRequest updatedReq) async {
      updatedReq.context.forEach((String key, Object? value) {
        request.setValue<Object?>(key, value);
      });

      final zestResponse = await Future<ZestResponse>.sync(() => next(request));
      final responseHeaders = <String, List<String>>{
        ...zestResponse.headers,
      };
      if (zestResponse.contentType != null &&
          !responseHeaders.containsKey(HttpHeaders.contentTypeHeader)) {
        responseHeaders[HttpHeaders.contentTypeHeader] = <String>[
          zestResponse.contentType!,
        ];
      }

      return ShelfBridgeResponse._(
        statusCode: zestResponse.statusCode,
        headersAll: responseHeaders,
        context: const <String, Object?>{},
        bodyBytes: zestResponse.bodyBytes,
        bodyStream: zestResponse.bodyStream,
      );
    });

    final shelfResponse =
        await Future<ShelfBridgeResponse>.sync(() => wrapped(shelfRequest));
    shelfResponse.context.forEach((String key, Object? value) {
      request.setValue<Object?>(key, value);
    });
    return shelfResponse._toZestResponse();
  };
}

Map<String, List<String>> _freezeHeaders(Map<String, List<String>> source) {
  return Map<String, List<String>>.unmodifiable(
    source.map(
      (String k, List<String> v) => MapEntry<String, List<String>>(
        k.toLowerCase(),
        List<String>.unmodifiable(v),
      ),
    ),
  );
}

Map<String, String> _flattenHeaders(Map<String, List<String>> source) {
  if (source.isEmpty) {
    return const <String, String>{};
  }
  return Map<String, String>.unmodifiable(
    source.map(
      (String k, List<String> v) =>
          MapEntry<String, String>(k.toLowerCase(), v.join(', ')),
    ),
  );
}

Map<String, List<String>> _mergeHeaders(
  Map<String, List<String>> base,
  Map<String, Object?>? updates,
) {
  final merged = <String, List<String>>{
    for (final entry in base.entries)
      entry.key.toLowerCase(): List<String>.of(entry.value),
  };
  if (updates == null) {
    return merged;
  }
  for (final entry in updates.entries) {
    final key = entry.key.toLowerCase();
    final value = entry.value;
    if (value == null) {
      merged.remove(key);
    } else if (value is List<String>) {
      merged[key] = List<String>.of(value);
    } else if (value is Iterable<Object?>) {
      merged[key] = value.map((Object? item) => '$item').toList();
    } else {
      merged[key] = <String>['$value'];
    }
  }
  return merged;
}
