import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/lifecycle.dart';
import '../di/disposable.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../validation/dto.dart';

/// Immutable representation of a Server-Sent Events (`text/event-stream`)
/// message formatted according to the WHATWG SSE wire specification.
@immutable
class SseEvent {
  /// Creates an [SseEvent].
  ///
  /// Throws [ArgumentError] if [id] or [event] contains CR/LF (`\r`, `\n`)
  /// characters (or NUL in [id]), or if [retry] is negative.
  SseEvent({
    required this.data,
    this.id,
    this.event,
    this.retry,
  }) {
    final eventId = id;
    if (eventId != null &&
        (eventId.contains('\n') ||
            eventId.contains('\r') ||
            eventId.contains('\u0000'))) {
      throw ArgumentError.value(
        eventId,
        'id',
        'SSE event id must not contain CR, LF, or NUL characters.',
      );
    }
    final eventName = event;
    if (eventName != null &&
        (eventName.contains('\n') || eventName.contains('\r'))) {
      throw ArgumentError.value(
        eventName,
        'event',
        'SSE event name must not contain CR or LF characters.',
      );
    }
    final retryDuration = retry;
    if (retryDuration != null && retryDuration.isNegative) {
      throw ArgumentError.value(
        retryDuration,
        'retry',
        'SSE retry duration cannot be negative.',
      );
    }
  }

  /// Creates an [SseEvent] whose [data] is JSON-encoded via `jsonEncode`
  /// (supporting [ZestSerializable], [DateTime], and [Enum] values).
  factory SseEvent.json(
    Object? payload, {
    String? event,
    String? id,
    Duration? retry,
  }) {
    return SseEvent(
      data: jsonEncode(payload, toEncodable: zestJsonToEncodable),
      event: event,
      id: id,
      retry: retry,
    );
  }

  /// Optional last-event ID (`id: ...`).
  final String? id;

  /// Optional named event type (`event: ...`).
  final String? event;

  /// Event payload (`data: ...`). Multi-line strings emit one `data: ` line
  /// per line.
  final String data;

  /// Optional reconnection interval hint (`retry: <milliseconds>`).
  final Duration? retry;

  /// Serializes this event to strict SSE wire text ending with a blank line
  /// (`\n\n`).
  String format() {
    final buffer = StringBuffer();
    final eventId = id;
    if (eventId != null) {
      buffer
        ..write('id: ')
        ..write(eventId)
        ..write('\n');
    }

    final eventName = event;
    if (eventName != null) {
      buffer
        ..write('event: ')
        ..write(eventName)
        ..write('\n');
    }

    final retryDuration = retry;
    if (retryDuration != null) {
      buffer
        ..write('retry: ')
        ..write(retryDuration.inMilliseconds)
        ..write('\n');
    }

    final normalized = data.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final lines = normalized.split('\n');
    for (final line in lines) {
      buffer
        ..write('data: ')
        ..write(line)
        ..write('\n');
    }
    buffer.write('\n');
    return buffer.toString();
  }

  /// Returns the UTF-8 encoded SSE wire payload bytes for [format].
  Uint8List toBytes() => Uint8List.fromList(utf8.encode(format()));

  @override
  String toString() => format();
}

final class _SseByteRelay {
  _SseByteRelay({
    required Stream<SseEvent> events,
    required Duration? keepAliveInterval,
    required List<int> keepAliveBytes,
    FutureOr<void> Function()? onClose,
  })  : _events = events,
        _keepAliveInterval = keepAliveInterval,
        _keepAliveBytes = keepAliveBytes,
        _onClose = onClose {
    _controller = StreamController<List<int>>(
      onListen: _start,
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      onCancel: close,
    );
  }

  final Stream<SseEvent> _events;
  final Duration? _keepAliveInterval;
  final List<int> _keepAliveBytes;
  final FutureOr<void> Function()? _onClose;

  late final StreamController<List<int>> _controller;
  StreamSubscription<SseEvent>? _subscription;
  Timer? _keepAliveTimer;
  var _closed = false;

  Stream<List<int>> get stream => _controller.stream;

  void _start() {
    if (_closed) {
      return;
    }
    _subscription = _events.listen(
      (SseEvent event) {
        if (!_closed && !_controller.isClosed) {
          _controller.add(event.toBytes());
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_closed && !_controller.isClosed) {
          _controller.addError(error, stackTrace);
        }
      },
      onDone: () {
        unawaited(close());
      },
      cancelOnError: false,
    );

    final interval = _keepAliveInterval;
    if (interval != null) {
      _keepAliveTimer = Timer.periodic(interval, (_) {
        if (!_closed && !_controller.isClosed) {
          _controller.add(_keepAliveBytes);
        }
      });
    }
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;

    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      await sub.cancel();
    }
    if (!_controller.isClosed) {
      await _controller.close();
    }
    final callback = _onClose;
    if (callback != null) {
      await callback();
    }
  }
}

/// Converts a stream of [SseEvent]s into UTF-8 SSE wire bytes with optional
/// periodic comment keep-alive frames.
Stream<List<int>> encodeSseEventStream(
  Stream<SseEvent> events, {
  Duration? keepAliveInterval,
  String keepAliveComment = ': keep-alive\n\n',
  FutureOr<void> Function()? onClose,
}) {
  return _createSseRelay(
    events,
    keepAliveInterval: keepAliveInterval,
    keepAliveComment: keepAliveComment,
    onClose: onClose,
  ).stream;
}

_SseByteRelay _createSseRelay(
  Stream<SseEvent> events, {
  Duration? keepAliveInterval,
  String keepAliveComment = ': keep-alive\n\n',
  FutureOr<void> Function()? onClose,
}) {
  if (keepAliveInterval != null && keepAliveInterval <= Duration.zero) {
    throw ArgumentError.value(
      keepAliveInterval,
      'keepAliveInterval',
      'keepAliveInterval must be greater than Duration.zero.',
    );
  }
  final keepAliveBytes = utf8.encode(
    keepAliveComment.endsWith('\n\n')
        ? keepAliveComment
        : '${keepAliveComment.trimRight()}\n\n',
  );
  return _SseByteRelay(
    events: events,
    keepAliveInterval: keepAliveInterval,
    keepAliveBytes: keepAliveBytes,
    onClose: onClose,
  );
}

/// Individual Server-Sent Events push channel backed by a [StreamController].
class SseChannel {
  /// Creates an [SseChannel].
  SseChannel({
    String? id,
    void Function(SseChannel channel)? onDisconnect,
  })  : id = id ?? ZestRequest.generateId(),
        _onDisconnect = onDisconnect {
    _controller = StreamController<SseEvent>(
      onCancel: () {
        unawaited(_handleDisconnect());
      },
    );
  }

  /// Unique identifier for this subscriber channel.
  final String id;

  final void Function(SseChannel channel)? _onDisconnect;
  late final StreamController<SseEvent> _controller;
  final Completer<void> _doneCompleter = Completer<void>();

  bool _closed = false;
  void Function()? _untrackRealtime;

  /// Stream of [SseEvent]s emitted on this channel.
  Stream<SseEvent> get stream => _controller.stream;

  /// Whether this channel has closed or disconnected.
  bool get isClosed => _closed;

  /// Completes once this channel closes or disconnects.
  Future<void> get done => _doneCompleter.future;

  /// Pushes [event] to this channel, returning `true` if queued or `false` if
  /// already closed.
  bool send(SseEvent event) {
    if (_closed || _controller.isClosed) {
      return false;
    }
    _controller.add(event);
    return true;
  }

  /// Convenience alias for [send].
  bool publish(SseEvent event) => send(event);

  /// Encodes [data] as JSON and pushes a named [SseEvent] to this channel.
  bool sendJson(
    String eventName,
    Object? data, {
    String? id,
    Duration? retry,
  }) {
    return send(
      SseEvent.json(
        data,
        event: eventName,
        id: id,
        retry: retry,
      ),
    );
  }

  /// Builds a streaming [ZestResponse.sse] bound to this channel and attaches
  /// clean shutdown tracking if [request] is supplied.
  ZestResponse toResponse({
    ZestRequest? request,
    Duration? keepAliveInterval,
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    if (request != null) {
      _untrackRealtime = request.trackRealtimeCloser(close);
    }
    return ZestResponse.sse(
      stream,
      keepAliveInterval: keepAliveInterval,
      statusCode: statusCode,
      headers: headers,
      onClose: _handleDisconnect,
    );
  }

  /// Closes this channel cleanly (idempotent).
  Future<void> close() async {
    await _handleDisconnect();
  }

  Future<void> _handleDisconnect() async {
    if (_closed) {
      return;
    }
    _closed = true;
    final untrack = _untrackRealtime;
    _untrackRealtime = null;
    untrack?.call();

    _onDisconnect?.call(this);

    if (!_controller.isClosed) {
      await _controller.close();
    }
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }
}

/// Multi-client Server-Sent Events pub-sub hub with automatic disconnect
/// cleanup and [ZestLifecycle] / [AsyncDisposable] shutdown support.
class SseBroadcaster implements ZestLifecycle, AsyncDisposable {
  /// Creates an [SseBroadcaster].
  SseBroadcaster({
    this.keepAliveInterval,
    this.defaultRetry,
  });

  /// Default periodic keep-alive comment interval applied to connected
  /// clients unless overridden per [connect] call.
  final Duration? keepAliveInterval;

  /// Optional initial `retry:` hint sent automatically upon [connect].
  final Duration? defaultRetry;

  final Map<String, SseChannel> _clients = <String, SseChannel>{};
  bool _closed = false;

  /// Number of currently connected SSE clients.
  int get clientCount => _clients.length;

  /// Unmodifiable snapshot of currently connected [SseChannel] clients.
  List<SseChannel> get clients =>
      List<SseChannel>.unmodifiable(_clients.values);

  /// Whether [closeAll] has been called on this broadcaster.
  bool get isClosed => _closed;

  /// Registers [request] as a live SSE subscriber and returns a streaming
  /// [ZestResponse.sse] configured with SSE headers and shutdown tracking.
  ///
  /// Throws [StateError] if [closeAll] has already closed this broadcaster.
  ZestResponse connect(
    ZestRequest request, {
    String? clientId,
    Duration? keepAliveInterval,
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
    void Function(SseChannel channel)? onConnect,
  }) {
    if (_closed) {
      throw StateError('SseBroadcaster has been closed.');
    }

    final channel = SseChannel(
      id: clientId,
      onDisconnect: (SseChannel disconnected) {
        _clients.remove(disconnected.id);
      },
    );
    _clients[channel.id] = channel;

    final retryHint = defaultRetry;
    if (retryHint != null) {
      channel.send(SseEvent(data: '', retry: retryHint));
    }
    onConnect?.call(channel);

    return channel.toResponse(
      request: request,
      keepAliveInterval: keepAliveInterval ?? this.keepAliveInterval,
      statusCode: statusCode,
      headers: headers,
    );
  }

  /// Broadcasts [event] to all connected clients, returning the number of
  /// active channels notified.
  int publish(SseEvent event) {
    if (_closed || _clients.isEmpty) {
      return 0;
    }
    var delivered = 0;
    final snapshot = List<SseChannel>.of(_clients.values);
    for (final client in snapshot) {
      if (client.send(event)) {
        delivered++;
      } else {
        _clients.remove(client.id);
      }
    }
    return delivered;
  }

  /// JSON-encodes [data] and broadcasts a named [SseEvent] to all connected
  /// clients, returning the number of active channels notified.
  int publishJson(
    String eventName,
    Object? data, {
    String? id,
    Duration? retry,
  }) {
    return publish(
      SseEvent.json(
        data,
        event: eventName,
        id: id,
        retry: retry,
      ),
    );
  }

  /// Gracefully closes all active SSE client streams.
  Future<void> closeAll() async {
    _closed = true;
    if (_clients.isEmpty) {
      return;
    }
    final snapshot = List<SseChannel>.of(_clients.values);
    _clients.clear();
    await Future.wait<void>(
      snapshot.map((SseChannel channel) => channel.close()),
    );
  }

  @override
  void onInit() {}

  @override
  Future<void> onShutdown() => closeAll();

  @override
  Future<void> dispose() => closeAll();
}

/// Convenience SSE response helper on [ZestRequest].
extension ZestRequestSseExtension on ZestRequest {
  /// Returns an SSE streaming response backed by [events] with optional
  /// [keepAliveInterval] heartbeat comments and automatic Zest server shutdown
  /// termination.
  ZestResponse sse(
    Stream<SseEvent> events, {
    Duration? keepAliveInterval,
    String keepAliveComment = ': keep-alive\n\n',
    int statusCode = HttpStatus.ok,
    Map<String, String>? headers,
  }) {
    void Function()? untrack;
    final relay = _createSseRelay(
      events,
      keepAliveInterval: keepAliveInterval,
      keepAliveComment: keepAliveComment,
      onClose: () {
        untrack?.call();
        untrack = null;
      },
    );
    untrack = trackRealtimeCloser(relay.close);

    return ZestResponse.stream(
      relay.stream,
      contentType: 'text/event-stream; charset=utf-8',
      statusCode: statusCode,
      headers: <String, String>{
        HttpHeaders.cacheControlHeader: 'no-cache',
        HttpHeaders.connectionHeader: 'keep-alive',
        if (headers != null) ...headers,
      },
      flushBeforeStream: true,
    );
  }
}
