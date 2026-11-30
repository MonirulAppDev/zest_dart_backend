import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../errors/problem_details.dart';
import '../realtime/sse.dart';
import '../validation/dto.dart';

/// Immutable-friendly HTTP response builder and writer for Zest.
class ZestResponse {
  ZestResponse._({
    required int statusCode,
    String? contentType,
    Map<String, String>? headers,
    Uint8List? bodyBytes,
    Stream<List<int>>? bodyStream,
    bool flushBeforeStream = false,
    bool isUpgraded = false,
  })  : _statusCode = statusCode,
        _contentType = contentType,
        _bodyBytes = bodyBytes,
        _bodyStream = bodyStream,
        _flushBeforeStream = flushBeforeStream,
        _isUpgraded = isUpgraded {
    if (headers != null && headers.isNotEmpty) {
      for (final entry in headers.entries) {
        setHeader(entry.key, entry.value);
      }
    }
  }

  /// Creates a JSON response by encoding [body] with UTF-8 `jsonEncode`.
  ///
  /// Automatically invokes `toJson()` on [ZestSerializable] DTOs (including
  /// nested lists/maps), formats [DateTime] values as ISO-8601 strings, and
  /// serializes [Enum] values by `.name`.
  factory ZestResponse.json(
    Object? body, {
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    return ZestResponse.rawJson(
      jsonEncode(body, toEncodable: zestJsonToEncodable),
      statusCode: statusCode,
      headers: headers,
    );
  }

  /// Creates a JSON response directly from a pre-serialized JSON string.
  factory ZestResponse.rawJson(
    String encodedJson, {
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      contentType: 'application/json; charset=utf-8',
      headers: headers,
      bodyBytes: utf8.encode(encodedJson),
    );
  }

  /// Creates a standardized JSON error response from a [ZestException].
  factory ZestResponse.fromException(
    ZestException exception, {
    Map<String, String>? headers,
  }) {
    Map<String, String>? mergedHeaders = headers;
    if (exception is TooManyRequestsException &&
        exception.retryAfterSeconds != null) {
      mergedHeaders = <String, String>{
        if (headers != null) ...headers,
        HttpHeaders.retryAfterHeader: '${exception.retryAfterSeconds}',
      };
    }
    return ZestResponse.rawJson(
      exception.toJsonString(),
      statusCode: exception.statusCode,
      headers: mergedHeaders,
    );
  }

  /// Creates an RFC 9457 Problem Details (`application/problem+json`) response
  /// matching [problem.status].
  factory ZestResponse.problem(
    ProblemDetails problem, {
    Map<String, String>? headers,
  }) {
    RangeError.checkValueInInterval(problem.status, 100, 599, 'problem.status');
    return ZestResponse._(
      statusCode: problem.status,
      contentType: ProblemDetails.contentType,
      headers: headers,
      bodyBytes: utf8.encode(problem.toJsonString()),
    );
  }

  /// Creates a plain-text UTF-8 response.
  factory ZestResponse.text(
    String text, {
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      contentType: 'text/plain; charset=utf-8',
      headers: headers,
      bodyBytes: utf8.encode(text),
    );
  }

  /// Creates a binary response from [data].
  factory ZestResponse.bytes(
    Uint8List data, {
    String contentType = 'application/octet-stream',
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      contentType: contentType,
      headers: headers,
      bodyBytes: data,
    );
  }

  /// Creates an empty response (defaults to `204 No Content`).
  factory ZestResponse.empty({
    int statusCode = HttpStatus.noContent,
    Map<String, String>? headers,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      headers: headers,
    );
  }

  /// Creates a streaming response backed by [stream].
  factory ZestResponse.stream(
    Stream<List<int>> stream, {
    String contentType = 'application/octet-stream',
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
    bool flushBeforeStream = false,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      contentType: contentType,
      headers: headers,
      bodyStream: stream,
      flushBeforeStream: flushBeforeStream,
    );
  }

  /// Creates a Server-Sent Events (`text/event-stream`) response streaming
  /// [events] with standard SSE headers (`Cache-Control: no-cache`,
  /// `Connection: keep-alive`) and optional periodic [keepAliveInterval]
  /// comment frames.
  factory ZestResponse.sse(
    Stream<SseEvent> events, {
    Duration? keepAliveInterval,
    String keepAliveComment = ': keep-alive\n\n',
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
    FutureOr<void> Function()? onClose,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      contentType: 'text/event-stream; charset=utf-8',
      headers: <String, String>{
        HttpHeaders.cacheControlHeader: 'no-cache',
        HttpHeaders.connectionHeader: 'keep-alive',
        if (headers != null) ...headers,
      },
      bodyStream: encodeSseEventStream(
        events,
        keepAliveInterval: keepAliveInterval,
        keepAliveComment: keepAliveComment,
        onClose: onClose,
      ),
      flushBeforeStream: true,
    );
  }

  /// Sentinel response indicating the underlying HTTP connection was upgraded
  /// (for example to WebSocket) and should not be written to or closed by
  /// [ZestServer].
  factory ZestResponse.upgraded({
    int statusCode = HttpStatus.switchingProtocols,
  }) {
    return ZestResponse._(
      statusCode: statusCode,
      isUpgraded: true,
    );
  }

  int _statusCode;
  String? _contentType;
  final Uint8List? _bodyBytes;
  final Stream<List<int>>? _bodyStream;
  final bool _flushBeforeStream;
  final bool _isUpgraded;
  Map<String, List<String>>? _headers;

  /// HTTP status code for this response.
  int get statusCode => _statusCode;

  /// Effective `Content-Type` header value, if set.
  String? get contentType => _contentType;

  /// Raw buffered response body bytes, or `null` for empty/streaming responses.
  Uint8List? get bodyBytes => _bodyBytes;

  /// Streaming response body, or `null` for buffered/empty responses.
  Stream<List<int>>? get bodyStream => _bodyStream;

  /// Whether this response writes from a [Stream].
  bool get isStream => _bodyStream != null;

  /// Whether this response represents an already-upgraded socket connection
  /// (for example WebSocket).
  bool get isUpgraded => _isUpgraded;

  /// Materializes the full response payload bytes for in-memory test inspection.
  @internal
  Future<Uint8List> collectBodyBytes() async {
    final bytes = _bodyBytes;
    if (bytes != null) {
      return bytes;
    }
    final stream = _bodyStream;
    if (stream != null) {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in stream) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    }
    return Uint8List(0);
  }

  /// Unmodifiable snapshot of explicit response headers (excluding default
  /// [contentType] unless overridden via [setHeader]/[addHeader]).
  Map<String, List<String>> get headers {
    final map = _headers;
    if (map == null) {
      return const <String, List<String>>{};
    }
    return Map<String, List<String>>.unmodifiable(
      map.map(
        (String key, List<String> values) => MapEntry<String, List<String>>(
          key,
          List<String>.unmodifiable(values),
        ),
      ),
    );
  }

  /// Returns the first header value for [name] (case-insensitive), or `null`.
  String? header(String name) {
    final normalized = name.toLowerCase();
    final values = _headers?[normalized];
    if (values != null && values.isNotEmpty) {
      return values.first;
    }
    if (normalized == HttpHeaders.contentTypeHeader) {
      return _contentType;
    }
    return null;
  }

  /// Sets the HTTP [statusCode] fluently and returns `this`.
  ZestResponse status(int statusCode) {
    RangeError.checkValueInInterval(statusCode, 100, 599, 'statusCode');
    _statusCode = statusCode;
    return this;
  }

  /// Sets (replacing existing values) header [name] to [value] fluently.
  ZestResponse setHeader(String name, String value) {
    final normalized = name.toLowerCase();
    if (normalized == HttpHeaders.contentTypeHeader) {
      _contentType = value;
    }
    (_headers ??= <String, List<String>>{})[normalized] = <String>[value];
    return this;
  }

  /// Appends [value] to header [name] fluently without overwriting prior
  /// values.
  ZestResponse addHeader(String name, String value) {
    final normalized = name.toLowerCase();
    final map = _headers ??= <String, List<String>>{};
    final list = map.putIfAbsent(normalized, () => <String>[]);
    list.add(value);
    if (normalized == HttpHeaders.contentTypeHeader) {
      _contentType = list.last;
    }
    return this;
  }

  /// Writes status, headers, and payload to `dart:io`'s [httpResponse] and
  /// closes the response stream.
  Future<void> writeTo(HttpResponse httpResponse) async {
    httpResponse.statusCode = _statusCode;

    final customHeaders = _headers;
    final hasCustomContentType =
        customHeaders?.containsKey(HttpHeaders.contentTypeHeader) ?? false;

    if (_contentType != null && !hasCustomContentType) {
      httpResponse.headers.set(HttpHeaders.contentTypeHeader, _contentType!);
    }

    if (customHeaders != null) {
      for (final entry in customHeaders.entries) {
        final values = entry.value;
        if (values.length == 1) {
          httpResponse.headers.set(entry.key, values.first);
        } else {
          httpResponse.headers.removeAll(entry.key);
          for (final value in values) {
            httpResponse.headers.add(entry.key, value);
          }
        }
      }
    }

    final stream = _bodyStream;
    if (stream != null) {
      if (_flushBeforeStream) {
        httpResponse.bufferOutput = false;
        await httpResponse.flush();
        try {
          await httpResponse.addStream(stream);
          await httpResponse.close();
        } on SocketException {
          // Client disconnected mid-stream; SSE cancellation cleans up state.
        } on HttpException {
          // Socket already closed or aborted during disconnect/shutdown.
        }
        return;
      }
      await httpResponse.addStream(stream);
      await httpResponse.close();
      return;
    }

    final bytes = _bodyBytes;
    if (bytes != null && bytes.isNotEmpty) {
      httpResponse.contentLength = bytes.length;
      httpResponse.add(bytes);
      await httpResponse.close();
      return;
    }

    if (_statusCode != HttpStatus.noContent &&
        _statusCode != HttpStatus.notModified) {
      httpResponse.contentLength = 0;
    }
    await httpResponse.close();
  }
}
