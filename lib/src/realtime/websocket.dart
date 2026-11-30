import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/exceptions.dart';
import '../core/lifecycle.dart';
import '../core/zest_app.dart';
import '../di/disposable.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/router.dart';
import '../middleware/middleware.dart';
import '../validation/dto.dart';

/// Handler signature invoked after upgrading an incoming HTTP request to a
/// [ZestWebSocket].
typedef ZestWebSocketHandler = FutureOr<void> Function(
  ZestWebSocket socket,
  ZestRequest request,
);

/// Text message callback signature for [ZestWebSocket.onText].
typedef WebSocketTextListener = void Function(String message);

/// Binary message callback signature for [ZestWebSocket.onBinary].
typedef WebSocketBinaryListener = void Function(Uint8List data);

/// Error callback signature for [ZestWebSocket.onError].
typedef WebSocketErrorListener = void Function(
  Object error,
  StackTrace stackTrace,
);

/// Disconnect callback signature for [ZestWebSocket.onClose].
typedef WebSocketCloseListener = void Function(
  int? closeCode,
  String? closeReason,
);

/// High-level wrapper around a `dart:io` [WebSocket] providing connection
/// identity, metadata, room membership helpers, typed text/binary streams and
/// callbacks, JSON serialization, and clean shutdown integration.
class ZestWebSocket {
  ZestWebSocket._(
    this.raw, {
    String? id,
    this.userId,
    Map<String, Object?>? metadata,
    WebSocketRoomManager? roomManager,
  })  : id = id ?? ZestRequest.generateId(),
        metadata = metadata ?? <String, Object?>{},
        _roomManager = roomManager {
    _attachRawListener();
  }

  /// Creates a [ZestWebSocket] around an already-upgraded `dart:io`
  /// [WebSocket].
  factory ZestWebSocket.fromWebSocket(
    WebSocket socket, {
    String? id,
    String? userId,
    Map<String, Object?>? metadata,
    WebSocketRoomManager? roomManager,
  }) {
    final wrapped = ZestWebSocket._(
      socket,
      id: id,
      userId: userId,
      metadata: metadata,
      roomManager: roomManager,
    );
    roomManager?.track(wrapped);
    return wrapped;
  }

  /// Underlying `dart:io` [WebSocket].
  final WebSocket raw;

  /// Unique identifier generated for this connection.
  final String id;

  /// Optional authenticated user identifier attached by route handlers or
  /// middleware.
  String? userId;

  /// Mutable connection-scoped metadata map.
  final Map<String, Object?> metadata;

  final Set<String> _rooms = <String>{};
  final List<WebSocketTextListener> _textListeners = <WebSocketTextListener>[];
  final List<WebSocketBinaryListener> _binaryListeners =
      <WebSocketBinaryListener>[];
  final List<WebSocketErrorListener> _errorListeners =
      <WebSocketErrorListener>[];
  final List<WebSocketCloseListener> _closeListeners =
      <WebSocketCloseListener>[];

  final StreamController<String> _textController =
      StreamController<String>.broadcast();
  final StreamController<Uint8List> _binaryController =
      StreamController<Uint8List>.broadcast();
  final StreamController<Object?> _messageController =
      StreamController<Object?>.broadcast();
  final StreamController<Object> _errorController =
      StreamController<Object>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();

  WebSocketRoomManager? _roomManager;
  StreamSubscription<dynamic>? _rawSubscription;
  void Function()? _untrackRealtime;
  bool _closed = false;
  int? _closeCode;
  String? _closeReason;

  /// Unmodifiable view of room names this socket currently belongs to.
  Set<String> get rooms => Set<String>.unmodifiable(_rooms);

  /// Whether this connection has closed.
  bool get isClosed => _closed;

  /// Negotiated subprotocol, if any.
  String? get protocol => raw.protocol;

  /// WebSocket close code captured on disconnect, if closed.
  int? get closeCode => _closeCode ?? raw.closeCode;

  /// WebSocket close reason captured on disconnect, if closed.
  String? get closeReason => _closeReason ?? raw.closeReason;

  /// Completes once the socket finishes closing and all room cleanups run.
  Future<void> get done {
    _resumeIfPaused();
    return _doneCompleter.future;
  }

  /// Broadcast stream of incoming UTF-8 text messages.
  Stream<String> get textMessages {
    _resumeIfPaused();
    return _textController.stream;
  }

  /// Broadcast stream of incoming binary frames.
  Stream<Uint8List> get binaryMessages {
    _resumeIfPaused();
    return _binaryController.stream;
  }

  /// Broadcast stream of all incoming messages (`String` or `Uint8List`).
  Stream<Object?> get messages {
    _resumeIfPaused();
    return _messageController.stream;
  }

  /// Broadcast stream of socket errors.
  Stream<Object> get errorStream {
    _resumeIfPaused();
    return _errorController.stream;
  }

  /// Registers a text message [listener] (cleaned up automatically on close).
  void onText(WebSocketTextListener listener) {
    _textListeners.add(listener);
    _resumeIfPaused();
  }

  /// Registers a binary message [listener] (cleaned up automatically on close).
  void onBinary(WebSocketBinaryListener listener) {
    _binaryListeners.add(listener);
    _resumeIfPaused();
  }

  /// Registers a socket error [listener] (cleaned up automatically on close).
  void onError(WebSocketErrorListener listener) {
    _errorListeners.add(listener);
    _resumeIfPaused();
  }

  /// Registers a disconnect [listener] invoked once with `(closeCode, closeReason)`.
  void onClose(WebSocketCloseListener listener) {
    if (_closed) {
      listener(_closeCode, _closeReason);
      return;
    }
    _closeListeners.add(listener);
  }

  /// Joins [room], registering membership with the attached [WebSocketRoomManager]
  /// when available.
  void joinRoom(String room) {
    final normalized = _normalizeRoomName(room);
    if (_closed) {
      return;
    }
    final manager = _roomManager;
    if (manager != null) {
      manager.join(normalized, this);
    } else {
      _rooms.add(normalized);
    }
  }

  /// Leaves [room], removing membership from the attached [WebSocketRoomManager]
  /// when available.
  void leaveRoom(String room) {
    final normalized = _normalizeRoomName(room);
    final manager = _roomManager;
    if (manager != null) {
      manager.leave(normalized, this);
    } else {
      _rooms.remove(normalized);
    }
  }

  /// Leaves every joined room.
  void leaveAllRooms() {
    if (_rooms.isEmpty) {
      return;
    }
    final manager = _roomManager;
    if (manager != null) {
      for (final room in List<String>.of(_rooms)) {
        manager.leave(room, this);
      }
    } else {
      _rooms.clear();
    }
  }

  /// Sends a UTF-8 text frame [data] if the socket is open.
  Future<void> sendText(String data) async {
    if (_closed || raw.readyState != WebSocket.open) {
      return;
    }
    try {
      raw.add(data);
    } catch (_) {
      await _handleClosed();
    }
  }

  /// Sends a binary frame [data] if the socket is open.
  Future<void> sendBinary(List<int> data) async {
    if (_closed || raw.readyState != WebSocket.open) {
      return;
    }
    try {
      raw.add(data is Uint8List ? data : Uint8List.fromList(data));
    } catch (_) {
      await _handleClosed();
    }
  }

  /// JSON-encodes [payload] (supporting [ZestSerializable], [DateTime], and
  /// [Enum]) and sends it as a text frame.
  Future<void> sendJson(Object? payload) {
    return sendText(encodeWebSocketJson(payload));
  }

  /// Gracefully closes this WebSocket connection and cleans up room state.
  Future<void> close([int? code, String? reason]) async {
    if (_closed) {
      await _doneCompleter.future;
      return;
    }
    try {
      if (raw.readyState == WebSocket.open ||
          raw.readyState == WebSocket.connecting) {
        await raw.close(code, reason);
      }
    } catch (_) {
      // Ignore already-closed transport failures during teardown.
    } finally {
      await _handleClosed(fallbackCode: code, fallbackReason: reason);
    }
  }

  void _attachRawListener() {
    _rawSubscription = raw.listen(
      (dynamic frame) {
        if (frame is String) {
          if (_textListeners.isNotEmpty) {
            for (final listener
                in List<WebSocketTextListener>.of(_textListeners)) {
              listener(frame);
            }
          }
          if (!_textController.isClosed) {
            _textController.add(frame);
          }
          if (!_messageController.isClosed) {
            _messageController.add(frame);
          }
        } else if (frame is List<int>) {
          final bytes = frame is Uint8List ? frame : Uint8List.fromList(frame);
          if (_binaryListeners.isNotEmpty) {
            for (final listener
                in List<WebSocketBinaryListener>.of(_binaryListeners)) {
              listener(bytes);
            }
          }
          if (!_binaryController.isClosed) {
            _binaryController.add(bytes);
          }
          if (!_messageController.isClosed) {
            _messageController.add(bytes);
          }
        } else if (!_messageController.isClosed) {
          _messageController.add(frame);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (_errorListeners.isNotEmpty) {
          for (final listener
              in List<WebSocketErrorListener>.of(_errorListeners)) {
            listener(error, stackTrace);
          }
        }
        if (!_errorController.isClosed) {
          _errorController.addError(error, stackTrace);
        }
        unawaited(_handleClosed());
      },
      onDone: () {
        unawaited(_handleClosed());
      },
      cancelOnError: false,
    );
    // Pause briefly during initial synchronous/async handler attachment so
    // immediate client frames are never missed before onText() runs.
    _rawSubscription?.pause();
  }

  void _resumeIfPaused() {
    final sub = _rawSubscription;
    if (sub != null && sub.isPaused) {
      sub.resume();
    }
  }

  Future<void> _handleClosed({
    int? fallbackCode,
    String? fallbackReason,
  }) async {
    if (_closed) {
      return;
    }
    _closed = true;
    _closeCode = raw.closeCode ?? fallbackCode;
    _closeReason = raw.closeReason ?? fallbackReason;

    final untrack = _untrackRealtime;
    _untrackRealtime = null;
    untrack?.call();

    final sub = _rawSubscription;
    _rawSubscription = null;
    if (sub != null) {
      await sub.cancel();
    }

    _roomManager?.untrack(this);
    _rooms.clear();

    final closeCodeValue = _closeCode;
    final closeReasonValue = _closeReason;
    final closeListeners = List<WebSocketCloseListener>.of(_closeListeners);
    _textListeners.clear();
    _binaryListeners.clear();
    _errorListeners.clear();
    _closeListeners.clear();

    for (final listener in closeListeners) {
      listener(closeCodeValue, closeReasonValue);
    }

    if (!_textController.isClosed) {
      await _textController.close();
    }
    if (!_binaryController.isClosed) {
      await _binaryController.close();
    }
    if (!_messageController.isClosed) {
      await _messageController.close();
    }
    if (!_errorController.isClosed) {
      await _errorController.close();
    }
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }
}

/// Room-based WebSocket pub-sub registry with automatic client/room cleanup on
/// disconnect and [ZestLifecycle] / [AsyncDisposable] shutdown support.
class WebSocketRoomManager implements ZestLifecycle, AsyncDisposable {
  final Set<ZestWebSocket> _clients = <ZestWebSocket>{};
  final Map<String, Set<ZestWebSocket>> _rooms = <String, Set<ZestWebSocket>>{};

  /// Total number of connected sockets tracked by this manager.
  int get clientCount => _clients.length;

  /// Number of active non-empty rooms.
  int get roomCount => _rooms.length;

  /// Unmodifiable set of currently active room names.
  Set<String> get roomNames => Set<String>.unmodifiable(_rooms.keys);

  /// Tracks [socket] in this manager (automatically associating room helpers).
  void track(ZestWebSocket socket) {
    if (socket.isClosed) {
      return;
    }
    final existingManager = socket._roomManager;
    if (existingManager != null && !identical(existingManager, this)) {
      throw StateError(
        'ZestWebSocket(${socket.id}) is already managed by another '
        'WebSocketRoomManager.',
      );
    }
    socket._roomManager = this;
    _clients.add(socket);

    // Sync any rooms added locally before the manager attached.
    for (final room in socket._rooms) {
      (_rooms[room] ??= <ZestWebSocket>{}).add(socket);
    }
  }

  /// Removes [socket] from all joined rooms and stops tracking it.
  void untrack(ZestWebSocket socket) {
    _clients.remove(socket);
    for (final room in List<String>.of(socket._rooms)) {
      _removeFromRoom(room, socket);
    }
  }

  /// Adds [socket] to [room].
  void join(String room, ZestWebSocket socket) {
    final normalized = _normalizeRoomName(room);
    if (socket.isClosed) {
      return;
    }
    track(socket);
    socket._rooms.add(normalized);
    (_rooms[normalized] ??= <ZestWebSocket>{}).add(socket);
  }

  /// Removes [socket] from [room], pruning the room entry when empty.
  void leave(String room, ZestWebSocket socket) {
    final normalized = _normalizeRoomName(room);
    _removeFromRoom(normalized, socket);
  }

  /// Number of active clients currently in [room].
  int roomClientCount(String room) {
    final normalized = _normalizeRoomName(room);
    return _rooms[normalized]?.length ?? 0;
  }

  /// Returns an unmodifiable snapshot of clients currently in [room].
  Set<ZestWebSocket> clientsInRoom(String room) {
    final normalized = _normalizeRoomName(room);
    final members = _rooms[normalized];
    if (members == null || members.isEmpty) {
      return const <ZestWebSocket>{};
    }
    return Set<ZestWebSocket>.unmodifiable(members);
  }

  /// Broadcasts [payload] to every client in [room] except optional [exclude].
  ///
  /// `String` payloads are sent as text frames, `Uint8List` payloads as binary
  /// frames, and any other object is pre-encoded once as JSON.
  Future<void> broadcastToRoom(
    String room,
    Object? payload, {
    ZestWebSocket? exclude,
  }) async {
    final normalized = _normalizeRoomName(room);
    final members = _rooms[normalized];
    if (members == null || members.isEmpty) {
      return;
    }
    await _broadcastToTargets(
      List<ZestWebSocket>.of(members),
      payload,
      exclude: exclude,
    );
  }

  /// Broadcasts [payload] to every tracked connected client except optional
  /// [exclude].
  Future<void> broadcastAll(
    Object? payload, {
    ZestWebSocket? exclude,
  }) async {
    if (_clients.isEmpty) {
      return;
    }
    await _broadcastToTargets(
      List<ZestWebSocket>.of(_clients),
      payload,
      exclude: exclude,
    );
  }

  /// Closes all tracked WebSocket connections cleanly and clears all rooms.
  Future<void> closeAll([int? code, String? reason]) async {
    if (_clients.isEmpty && _rooms.isEmpty) {
      return;
    }
    final snapshot = List<ZestWebSocket>.of(_clients);
    _clients.clear();
    _rooms.clear();
    await Future.wait<void>(
      snapshot.map((ZestWebSocket socket) => socket.close(code, reason)),
    );
  }

  @override
  void onInit() {}

  @override
  Future<void> onShutdown() =>
      closeAll(WebSocketStatus.goingAway, 'Server shutting down');

  @override
  Future<void> dispose() => onShutdown();

  void _removeFromRoom(String room, ZestWebSocket socket) {
    socket._rooms.remove(room);
    final members = _rooms[room];
    if (members == null) {
      return;
    }
    members.remove(socket);
    if (members.isEmpty) {
      _rooms.remove(room);
    }
  }

  Future<void> _broadcastToTargets(
    List<ZestWebSocket> targets,
    Object? payload, {
    ZestWebSocket? exclude,
  }) async {
    if (payload is Uint8List) {
      await Future.wait<void>(<Future<void>>[
        for (final client in targets)
          if (!_isExcluded(client, exclude)) client.sendBinary(payload),
      ]);
      return;
    }

    final textPayload =
        payload is String ? payload : encodeWebSocketJson(payload);
    await Future.wait<void>(<Future<void>>[
      for (final client in targets)
        if (!_isExcluded(client, exclude)) client.sendText(textPayload),
    ]);
  }

  static bool _isExcluded(ZestWebSocket candidate, ZestWebSocket? exclude) {
    return exclude != null &&
        (identical(candidate, exclude) || candidate.id == exclude.id);
  }
}

/// WebSocket route registration extension on [ZestRouter] and [ZestRouteGroup].
extension ZestWebSocketRouterExtension on ZestRouteRegistrar {
  /// Registers a WebSocket upgrade endpoint at [path].
  ///
  /// Non-upgrade HTTP requests are rejected cleanly with `426 Upgrade Required`
  /// (and `Upgrade: websocket`, `Connection: Upgrade` headers).
  void ws(
    String path,
    ZestWebSocketHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    WebSocketRoomManager? roomManager,
    CompressionOptions compression = CompressionOptions.compressionDefault,
    FutureOr<String?> Function(List<String> protocols)? protocolSelector,
    void Function(Object error, StackTrace stackTrace)? onUpgradeError,
  }) {
    get(
      path,
      _buildWebSocketRouteHandler(
        handler,
        roomManager: roomManager,
        compression: compression,
        protocolSelector: protocolSelector,
        onUpgradeError: onUpgradeError,
      ),
      middlewares: middlewares,
      excludeFromOpenApi: true,
    );
  }
}

/// WebSocket route registration extension on [Zest].
extension ZestWebSocketAppExtension on Zest {
  /// Registers a WebSocket upgrade endpoint at [path] on [router] and returns
  /// `this`.
  ///
  /// Non-upgrade HTTP requests are rejected cleanly with `426 Upgrade Required`.
  Zest ws(
    String path,
    ZestWebSocketHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    WebSocketRoomManager? roomManager,
    CompressionOptions compression = CompressionOptions.compressionDefault,
    FutureOr<String?> Function(List<String> protocols)? protocolSelector,
    void Function(Object error, StackTrace stackTrace)? onUpgradeError,
  }) {
    router.ws(
      path,
      handler,
      middlewares: middlewares,
      roomManager: roomManager,
      compression: compression,
      protocolSelector: protocolSelector,
      onUpgradeError: onUpgradeError,
    );
    return this;
  }
}

ZestHandler _buildWebSocketRouteHandler(
  ZestWebSocketHandler handler, {
  WebSocketRoomManager? roomManager,
  required CompressionOptions compression,
  FutureOr<String?> Function(List<String> protocols)? protocolSelector,
  void Function(Object error, StackTrace stackTrace)? onUpgradeError,
}) {
  return (ZestRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request.raw)) {
      return ZestResponse.fromException(
        ZestException(
          statusCode: HttpStatus.upgradeRequired,
          code: 'UPGRADE_REQUIRED',
          message: 'WebSocket upgrade required.',
        ),
        headers: const <String, String>{
          HttpHeaders.upgradeHeader: 'websocket',
        },
      );
    }

    final resolvedManager =
        roomManager ?? request.scope.tryGet<WebSocketRoomManager>();

    final ZestWebSocket socket;
    try {
      socket = ZestWebSocket.fromWebSocket(
        await WebSocketTransformer.upgrade(
          request.raw,
          protocolSelector: protocolSelector,
          compression: compression,
        ),
        roomManager: resolvedManager,
      );
    } on WebSocketException catch (error, stackTrace) {
      onUpgradeError?.call(error, stackTrace);
      return ZestResponse.upgraded();
    } catch (error, stackTrace) {
      onUpgradeError?.call(error, stackTrace);
      return ZestResponse.upgraded();
    }
    socket._untrackRealtime = request.trackRealtimeCloser(
      () => socket.close(WebSocketStatus.goingAway, 'Server shutting down'),
    );

    try {
      await Future<void>.sync(() => handler(socket, request));
    } finally {
      socket._resumeIfPaused();
    }

    return ZestResponse.upgraded();
  };
}

/// Encodes [payload] as JSON supporting [ZestSerializable], [DateTime], and
/// [Enum] values.
String encodeWebSocketJson(Object? payload) {
  return jsonEncode(payload, toEncodable: zestJsonToEncodable);
}

String _normalizeRoomName(String room) {
  final trimmed = room.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError.value(room, 'room', 'Room name cannot be empty.');
  }
  return trimmed;
}
