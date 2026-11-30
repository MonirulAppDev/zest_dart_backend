import 'dart:async';

import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';
import '../security/security_toolkit.dart';
import 'json_logger.dart';

/// OpenTelemetry-compatible span role classification.
enum SpanKind {
  internal,
  server,
  client,
  producer,
  consumer,
}

/// Canonical span completion outcome codes.
enum SpanStatusCode {
  unset,
  ok,
  error,
}

/// Immutable status descriptor attached to a [TraceSpan].
@immutable
class SpanStatus {
  /// Creates a [SpanStatus].
  const SpanStatus({
    this.code = SpanStatusCode.unset,
    this.description,
  });

  /// Creates an error [SpanStatus] with optional diagnostic [description].
  const SpanStatus.error([this.description]) : code = SpanStatusCode.error;

  /// Successful completion status (`SpanStatusCode.ok`).
  static const SpanStatus ok = SpanStatus(code: SpanStatusCode.ok);

  /// Unset default status.
  static const SpanStatus unset = SpanStatus(code: SpanStatusCode.unset);

  /// Outcome status code.
  final SpanStatusCode code;

  /// Optional human-readable error note.
  final String? description;
}

/// Immutable W3C Trace Context (`traceparent` / `tracestate`) identity carrier.
@immutable
class TraceContext {
  /// Creates a [TraceContext].
  const TraceContext({
    required this.traceId,
    required this.spanId,
    this.traceFlags = 0x01,
    this.traceState,
  });

  /// Generates a fresh root [TraceContext] with random 32-hex [traceId] and
  /// 16-hex [spanId].
  factory TraceContext.generate({
    int traceFlags = 0x01,
    String? traceState,
  }) {
    return TraceContext(
      traceId: generateTraceId(),
      spanId: generateSpanId(),
      traceFlags: traceFlags,
      traceState: traceState,
    );
  }

  static final RegExp _traceIdPattern = RegExp(r'^[0-9a-f]{32}$');
  static final RegExp _spanIdPattern = RegExp(r'^[0-9a-f]{16}$');
  static final RegExp _flagsPattern = RegExp(r'^[0-9a-f]{2}$');

  /// 32-character lowercase hexadecimal W3C Trace ID.
  final String traceId;

  /// 16-character lowercase hexadecimal W3C Span ID.
  final String spanId;

  /// 8-bit W3C trace flags (`0x01` indicates sampled).
  final int traceFlags;

  /// Optional W3C `tracestate` header value.
  final String? traceState;

  /// Whether the W3C sampled flag (`0x01`) is enabled.
  bool get isSampled => (traceFlags & 0x01) != 0;

  /// Generates a cryptographically random non-zero 32-char lowercase hex
  /// Trace ID.
  static String generateTraceId() =>
      SecurityUtils.generateSecureToken(byteLength: 16, urlSafe: false);

  /// Generates a cryptographically random non-zero 16-char lowercase hex
  /// Span ID.
  static String generateSpanId() =>
      SecurityUtils.generateSecureToken(byteLength: 8, urlSafe: false);

  /// Parses an incoming W3C `traceparent` header (`00-<traceId>-<spanId>-<flags>`),
  /// returning `null` if absent, malformed, version `ff`, or all zeros.
  static TraceContext? tryParseTraceparent(
    String? headerValue, {
    String? traceState,
  }) {
    if (headerValue == null) {
      return null;
    }
    final trimmed = headerValue.trim().toLowerCase();
    final parts = trimmed.split('-');
    if (parts.length < 4) {
      return null;
    }
    final version = parts[0];
    final traceId = parts[1];
    final spanId = parts[2];
    final flagsHex = parts[3];

    if (version.length != 2 ||
        version == 'ff' ||
        !_flagsPattern.hasMatch(version)) {
      return null;
    }
    if (!_traceIdPattern.hasMatch(traceId) ||
        traceId == '00000000000000000000000000000000') {
      return null;
    }
    if (!_spanIdPattern.hasMatch(spanId) || spanId == '0000000000000000') {
      return null;
    }
    if (!_flagsPattern.hasMatch(flagsHex)) {
      return null;
    }

    final flags = int.parse(flagsHex, radix: 16);
    return TraceContext(
      traceId: traceId,
      spanId: spanId,
      traceFlags: flags,
      traceState: traceState?.trim(),
    );
  }

  /// Derives a child [TraceContext] sharing [traceId], [traceFlags], and
  /// [traceState] with a newly generated [spanId].
  TraceContext createChild({String? newSpanId}) {
    return TraceContext(
      traceId: traceId,
      spanId: newSpanId ?? generateSpanId(),
      traceFlags: traceFlags,
      traceState: traceState,
    );
  }

  /// Formats this context as a W3C `traceparent` header string.
  String toTraceparent() {
    final flagsHex = (traceFlags & 0xff).toRadixString(16).padLeft(2, '0');
    return '00-$traceId-$spanId-$flagsHex';
  }
}

/// Timestamped structured annotation recorded inside a [TraceSpan].
@immutable
class SpanEvent {
  /// Creates a [SpanEvent].
  SpanEvent({
    required this.name,
    required this.timestamp,
    Map<String, Object?> attributes = const <String, Object?>{},
  }) : attributes = Map<String, Object?>.unmodifiable(attributes);

  /// Event name (e.g., `'cache.miss'`, `'exception'`).
  final String name;

  /// UTC timestamp when the event occurred.
  final DateTime timestamp;

  /// Optional structured attributes attached to the event.
  final Map<String, Object?> attributes;

  /// Serializes this event to JSON.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'timestamp': timestamp.toUtc().toIso8601String(),
        if (attributes.isNotEmpty) 'attributes': attributes,
      };
}

/// Mutable distributed trace span tracking timing, parent-child links,
/// attributes, events, exceptions, and completion status.
class TraceSpan {
  /// Creates a [TraceSpan].
  TraceSpan({
    required this.name,
    required this.context,
    this.kind = SpanKind.internal,
    this.parentSpanId,
    required DateTime startTime,
    Map<String, Object?> attributes = const <String, Object?>{},
    DateTime Function()? clock,
    void Function(TraceSpan span)? onEnd,
  })  : startTime = startTime.toUtc(),
        _attributes = Map<String, Object?>.of(attributes),
        _clock = clock ?? DateTime.now,
        _onEnd = onEnd;

  /// Operation name identifying this span.
  final String name;

  /// OpenTelemetry span kind.
  final SpanKind kind;

  /// W3C trace/span context identifying this span.
  final TraceContext context;

  /// Parent span ID when nested inside another span, otherwise `null`.
  final String? parentSpanId;

  /// UTC start timestamp.
  final DateTime startTime;

  final Map<String, Object?> _attributes;
  final List<SpanEvent> _events = <SpanEvent>[];
  final DateTime Function() _clock;
  final void Function(TraceSpan span)? _onEnd;

  DateTime? _endTime;
  SpanStatus _status = SpanStatus.unset;

  /// UTC end timestamp, or `null` while still active.
  DateTime? get endTime => _endTime;

  /// Elapsed duration once [end] has been called, otherwise `null`.
  Duration? get duration => _endTime?.difference(startTime);

  /// Whether [end] has completed on this span.
  bool get isEnded => _endTime != null;

  /// Current [SpanStatus].
  SpanStatus get status => _status;

  /// Unmodifiable view of span attributes.
  Map<String, Object?> get attributes =>
      Map<String, Object?>.unmodifiable(_attributes);

  /// Unmodifiable list of recorded [SpanEvent]s.
  List<SpanEvent> get events => List<SpanEvent>.unmodifiable(_events);

  /// Sets an attribute [key] to [value] (ignored after [end]).
  void setAttribute(String key, Object? value) {
    if (isEnded) {
      return;
    }
    _attributes[key] = value;
  }

  /// Sets multiple [attrs] at once (ignored after [end]).
  void setAttributes(Map<String, Object?> attrs) {
    if (isEnded || attrs.isEmpty) {
      return;
    }
    _attributes.addAll(attrs);
  }

  /// Appends a timestamped [SpanEvent] onto this span.
  void addEvent(
    String eventName, {
    Map<String, Object?> attributes = const <String, Object?>{},
    DateTime? timestamp,
  }) {
    if (isEnded) {
      return;
    }
    _events.add(
      SpanEvent(
        name: eventName,
        timestamp: (timestamp ?? _clock()).toUtc(),
        attributes: attributes,
      ),
    );
  }

  /// Records an exception event and marks status as [SpanStatus.error].
  void recordException(Object error, [StackTrace? stackTrace]) {
    addEvent(
      'exception',
      attributes: <String, Object?>{
        'exception.type': '${error.runtimeType}',
        'exception.message': '$error',
        if (stackTrace != null) 'exception.stacktrace': '$stackTrace',
      },
    );
    setStatus(SpanStatus.error('$error'));
  }

  /// Updates [status] explicitly.
  void setStatus(SpanStatus status) {
    if (isEnded) {
      return;
    }
    _status = status;
  }

  /// Marks this span complete (idempotent).
  void end({DateTime? endTime, SpanStatus? status}) {
    if (isEnded) {
      return;
    }
    if (status != null) {
      _status = status;
    }
    _endTime = (endTime ?? _clock()).toUtc();
    _onEnd?.call(this);
  }

  /// Serializes this span into an OpenTelemetry-friendly JSON structure.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'kind': kind.name,
        'traceId': context.traceId,
        'spanId': context.spanId,
        if (parentSpanId != null) 'parentSpanId': parentSpanId,
        'traceparent': context.toTraceparent(),
        'startTime': startTime.toUtc().toIso8601String(),
        if (_endTime != null) 'endTime': _endTime!.toUtc().toIso8601String(),
        if (duration != null) 'durationMs': duration!.inMicroseconds / 1000.0,
        'status': <String, dynamic>{
          'code': _status.code.name,
          if (_status.description != null) 'description': _status.description,
        },
        if (_attributes.isNotEmpty) 'attributes': attributes,
        if (_events.isNotEmpty)
          'events':
              _events.map((SpanEvent e) => e.toJson()).toList(growable: false),
      };
}

/// Sink abstraction exporting completed [TraceSpan] batches.
abstract interface class SpanExporter {
  /// Exports a batch of completed [spans].
  Future<void> export(List<TraceSpan> spans);
}

/// In-memory [SpanExporter] retaining completed spans for inspection in tests.
class InMemorySpanExporter implements SpanExporter {
  final List<TraceSpan> _spans = <TraceSpan>[];

  /// Unmodifiable snapshot of exported spans in completion order.
  List<TraceSpan> get spans => List<TraceSpan>.unmodifiable(_spans);

  /// Returns all exported spans matching [spanName].
  List<TraceSpan> findByName(String spanName) => List<TraceSpan>.unmodifiable(
        _spans.where((TraceSpan s) => s.name == spanName),
      );

  /// Clears stored spans.
  void clear() => _spans.clear();

  @override
  Future<void> export(List<TraceSpan> spans) async {
    _spans.addAll(spans);
  }
}

/// [SpanExporter] emitting each completed span as a structured JSON log line
/// through [JsonLogger].
class JsonLogSpanExporter implements SpanExporter {
  /// Creates a [JsonLogSpanExporter] backed by [logger].
  JsonLogSpanExporter(this.logger, {this.level = LogLevel.info});

  /// Target structured logger.
  final JsonLogger logger;

  /// Log severity level used for exported span lines.
  final LogLevel level;

  @override
  Future<void> export(List<TraceSpan> spans) async {
    for (final span in spans) {
      logger.log(
        level,
        'trace.span:${span.name}',
        durationMs: span.duration == null
            ? null
            : span.duration!.inMicroseconds / 1000.0,
        fields: <String, Object?>{'span': span.toJson()},
      );
    }
  }
}

/// Distributed tracer managing root/child [TraceSpan] creation, Zone and
/// [ZestContext] propagation, and span export.
class ZestTracer {
  /// Creates a [ZestTracer].
  ZestTracer({
    this.serviceName = 'zest-service',
    this.exporter,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const Symbol _zoneKey = #zest.activeSpan;

  /// Custom [ZestContext] key storing the active [TraceSpan].
  static const String contextSpanKey = 'zest.activeSpan';

  /// Logical service name automatically added to created spans.
  final String serviceName;

  /// Optional exporter receiving finished spans from [runInSpan] and
  /// [tracingMiddleware].
  final SpanExporter? exporter;

  final DateTime Function() _clock;

  /// Returns the currently active [TraceSpan] in the current async [Zone] (or
  /// [ZestContext]), or `null` when untraced.
  static TraceSpan? get currentSpan {
    final zoned = Zone.current[_zoneKey];
    if (zoned is TraceSpan) {
      return zoned;
    }
    return ZestContext.current?.getValue<TraceSpan>(contextSpanKey);
  }

  /// Starts a new [TraceSpan] inheriting either explicit [parentSpan] /
  /// [parentContext] or the ambient [currentSpan] if active.
  TraceSpan startSpan(
    String name, {
    SpanKind kind = SpanKind.internal,
    TraceContext? parentContext,
    TraceSpan? parentSpan,
    Map<String, Object?> attributes = const <String, Object?>{},
    void Function(TraceSpan span)? onEnd,
  }) {
    final effectiveParent =
        parentSpan?.context ?? parentContext ?? currentSpan?.context;
    final spanContext = effectiveParent == null
        ? TraceContext.generate()
        : effectiveParent.createChild();

    return TraceSpan(
      name: name,
      kind: kind,
      context: spanContext,
      parentSpanId: effectiveParent?.spanId,
      startTime: _clock().toUtc(),
      attributes: <String, Object?>{
        'service.name': serviceName,
        ...attributes,
      },
      clock: _clock,
      onEnd: onEnd,
    );
  }

  /// Runs asynchronous or synchronous [body] inside a child [TraceSpan],
  /// propagating `ZestTracer.currentSpan` via [Zone] + [ZestContext], setting
  /// `SpanStatus.ok` or recording thrown errors, ending the span, and exporting
  /// it to [exporter].
  Future<T> runInSpan<T>(
    String name,
    FutureOr<T> Function(TraceSpan span) body, {
    SpanKind kind = SpanKind.internal,
    TraceContext? parentContext,
    TraceSpan? parentSpan,
    Map<String, Object?> attributes = const <String, Object?>{},
  }) async {
    final span = startSpan(
      name,
      kind: kind,
      parentContext: parentContext,
      parentSpan: parentSpan,
      attributes: attributes,
    );

    final activeContext = ZestContext.current;
    final previousContextSpan =
        activeContext?.getValue<TraceSpan>(contextSpanKey);
    activeContext?.setValue<TraceSpan>(contextSpanKey, span);

    try {
      final result = await runZoned<Future<T>>(
        () => Future<T>.sync(() => body(span)),
        zoneValues: <Object?, Object?>{_zoneKey: span},
      );
      if (span.status.code == SpanStatusCode.unset) {
        span.setStatus(SpanStatus.ok);
      }
      return result;
    } catch (error, stackTrace) {
      span.recordException(error, stackTrace);
      rethrow;
    } finally {
      activeContext?.setValue<TraceSpan?>(contextSpanKey, previousContextSpan);
      span.end();
      await exportSpan(span);
    }
  }

  /// Exports a single completed [span] when [exporter] is configured.
  Future<void> exportSpan(TraceSpan span) async {
    final exp = exporter;
    if (exp != null) {
      await exp.export(<TraceSpan>[span]);
    }
  }

  /// Exports [spans] when [exporter] is configured.
  Future<void> exportBatch(List<TraceSpan> spans) async {
    final exp = exporter;
    if (exp != null && spans.isNotEmpty) {
      await exp.export(spans);
    }
  }
}

/// Global/route middleware creating an OpenTelemetry server span per incoming
/// request, parsing/propagating W3C `traceparent`/`tracestate`, storing the active
/// span for nested service calls via `ZestTracer.currentSpan`, and exporting on
/// completion.
ZestMiddleware tracingMiddleware(
  ZestTracer tracer, {
  String traceparentHeader = 'traceparent',
  String tracestateHeader = 'tracestate',
  bool propagateResponseHeader = true,
}) {
  return (ZestRequest request, ZestNext next) async {
    final incomingContext = TraceContext.tryParseTraceparent(
      request.header(traceparentHeader),
      traceState: request.header(tracestateHeader),
    );

    final activeZestContext = ZestContext.current;

    return tracer.runInSpan<ZestResponse>(
      '${request.method.toUpperCase()} ${request.path}',
      kind: SpanKind.server,
      parentContext: incomingContext,
      attributes: <String, Object?>{
        'http.request.method': request.method.toUpperCase(),
        'url.path': request.path,
        'http.request_id': request.requestId,
      },
      (TraceSpan span) async {
        activeZestContext?.setValue<String>('traceId', span.context.traceId);
        activeZestContext?.setValue<String>('spanId', span.context.spanId);

        try {
          final response = await Future<ZestResponse>.sync(() => next(request));
          if (request.routePattern != null) {
            span.setAttribute('http.route', request.routePattern);
          }
          span.setAttribute('http.response.status_code', response.statusCode);
          if (response.statusCode >= 500) {
            span.setStatus(SpanStatus.error('HTTP ${response.statusCode}'));
          } else {
            span.setStatus(SpanStatus.ok);
          }
          if (propagateResponseHeader) {
            response.setHeader(traceparentHeader, span.context.toTraceparent());
          }
          return response;
        } on ZestException catch (exception) {
          span.setAttribute('http.response.status_code', exception.statusCode);
          if (exception.statusCode >= 500) {
            rethrow;
          }
          // Record 4xx error attributes cleanly without overwriting error flow.
          span.setAttribute('error.code', exception.code);
          rethrow;
        }
      },
    );
  };
}
