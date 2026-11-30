import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../cache/cache_store.dart';
import '../core/exceptions.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../security/security_toolkit.dart';
import 'middleware.dart';

/// Immutable cached HTTP response snapshot stored by [IdempotencyStore].
@immutable
class IdempotencyRecord {
  /// Creates a completed [IdempotencyRecord].
  IdempotencyRecord({
    required this.fingerprint,
    required this.statusCode,
    required Map<String, List<String>> headers,
    required Uint8List bodyBytes,
    this.contentType,
    required this.createdAt,
  })  : headers = Map<String, List<String>>.unmodifiable(
          headers.map(
            (String k, List<String> v) => MapEntry<String, List<String>>(
              k.toLowerCase(),
              List<String>.unmodifiable(v),
            ),
          ),
        ),
        bodyBytes = Uint8List.fromList(bodyBytes);

  /// Reconstructs an [IdempotencyRecord] from a JSON-serializable map.
  factory IdempotencyRecord.fromJson(Map<String, dynamic> json) {
    final rawHeaders =
        json['headers'] as Map<String, dynamic>? ?? const <String, dynamic>{};
    final decodedHeaders = <String, List<String>>{
      for (final entry in rawHeaders.entries)
        entry.key: (entry.value as List<dynamic>)
            .map((Object? item) => '$item')
            .toList(growable: false),
    };
    final rawBodyB64 = json['bodyB64'] as String? ?? '';
    return IdempotencyRecord(
      fingerprint: json['fingerprint'] as String,
      statusCode: (json['statusCode'] as num).toInt(),
      headers: decodedHeaders,
      bodyBytes: rawBodyB64.isEmpty
          ? Uint8List(0)
          : Uint8List.fromList(base64Decode(rawBodyB64)),
      contentType: json['contentType'] as String?,
      createdAt: DateTime.parse(json['createdAt'] as String).toUtc(),
    );
  }

  /// SHA-256 request fingerprint (`method + uri + body`).
  final String fingerprint;

  /// Cached HTTP response status code.
  final int statusCode;

  /// Cached response headers map.
  final Map<String, List<String>> headers;

  /// Cached response body payload bytes.
  final Uint8List bodyBytes;

  /// Optional cached `Content-Type` header.
  final String? contentType;

  /// UTC timestamp when the response was recorded.
  final DateTime createdAt;

  /// Serializes this record into a cache-friendly JSON map.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'fingerprint': fingerprint,
        'statusCode': statusCode,
        'headers': headers,
        'bodyB64': base64Encode(bodyBytes),
        if (contentType != null) 'contentType': contentType,
        'createdAt': createdAt.toUtc().toIso8601String(),
      };

  /// Materializes a fresh [ZestResponse] matching this cached snapshot,
  /// optionally tagging [replayHeaderName] with `'true'`.
  ZestResponse toResponse({
    bool replayed = false,
    String replayHeaderName = 'x-idempotency-replayed',
  }) {
    final response = (bodyBytes.isEmpty && contentType == null)
        ? ZestResponse.empty(statusCode: statusCode)
        : ZestResponse.bytes(
            bodyBytes,
            statusCode: statusCode,
            contentType: contentType ?? 'application/octet-stream',
          );
    for (final entry in headers.entries) {
      if (entry.key == HttpHeaders.contentTypeHeader && contentType != null) {
        continue;
      }
      for (final value in entry.value) {
        response.addHeader(entry.key, value);
      }
    }
    if (replayed) {
      response.setHeader(replayHeaderName, 'true');
    }
    return response;
  }

  /// Materializes a fresh replay [ZestResponse] with [replayHeaderName] set to
  /// `'true'`.
  ZestResponse toReplayResponse({
    String replayHeaderName = 'x-idempotency-replayed',
  }) =>
      toResponse(replayed: true, replayHeaderName: replayHeaderName);
}

/// Outcome status returned by [IdempotencyStore.tryReserve].
enum IdempotencyReserveStatus {
  /// Caller acquired execution lock and should run downstream handler.
  acquired,

  /// Identical completed record already exists and should be replayed.
  replay,

  /// Another request with the same key and matching fingerprint is in-flight.
  inFlight,

  /// Key was already used with a different request fingerprint (`409`).
  payloadMismatch,
}

/// Result returned by [IdempotencyStore.tryReserve].
@immutable
class IdempotencyReserveResult {
  const IdempotencyReserveResult._({
    required this.status,
    this.record,
    this.inFlightFuture,
  });

  /// Lock acquired for executing the downstream handler.
  const IdempotencyReserveResult.acquired()
      : this._(status: IdempotencyReserveStatus.acquired);

  /// Cached response available for immediate replay.
  const IdempotencyReserveResult.replay(IdempotencyRecord record)
      : this._(status: IdempotencyReserveStatus.replay, record: record);

  /// Duplicate request arrived while the first attempt is still executing.
  const IdempotencyReserveResult.inFlight({
    Future<IdempotencyRecord?>? inFlightFuture,
  }) : this._(
          status: IdempotencyReserveStatus.inFlight,
          inFlightFuture: inFlightFuture,
        );

  /// Request payload/method/path differs from stored/active fingerprint.
  const IdempotencyReserveResult.payloadMismatch()
      : this._(status: IdempotencyReserveStatus.payloadMismatch);

  /// Reservation status.
  final IdempotencyReserveStatus status;

  /// Completed cached record when [status] is [IdempotencyReserveStatus.replay].
  final IdempotencyRecord? record;

  /// Optional future completing when the active in-flight attempt finishes.
  final Future<IdempotencyRecord?>? inFlightFuture;
}

/// Storage contract backing [idempotencyMiddleware].
abstract interface class IdempotencyStore {
  /// Atomically reserves [key] for [fingerprint] or reports replay, in-flight
  /// conflict, or payload mismatch.
  Future<IdempotencyReserveResult> tryReserve(
    String key,
    String fingerprint, {
    required Duration ttl,
  });

  /// Persists a completed [record] under [key] for [ttl].
  Future<void> complete(
    String key,
    IdempotencyRecord record, {
    required Duration ttl,
  });

  /// Releases an active in-flight reservation without saving a replay response.
  Future<void> release(String key);
}

final class _MemorySlot {
  _MemorySlot({
    required this.fingerprint,
    required this.expiresAt,
    this.completer,
  });

  final String fingerprint;
  DateTime expiresAt;
  Completer<IdempotencyRecord?>? completer;
  IdempotencyRecord? completed;
}

/// Thread/microtask-safe in-memory [IdempotencyStore] with TTL expiration and
/// optional in-flight waiter futures.
class InMemoryIdempotencyStore implements IdempotencyStore {
  /// Creates an [InMemoryIdempotencyStore] with optional [clock] override.
  InMemoryIdempotencyStore({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, _MemorySlot> _slots = <String, _MemorySlot>{};

  @override
  Future<IdempotencyReserveResult> tryReserve(
    String key,
    String fingerprint, {
    required Duration ttl,
  }) async {
    final now = _clock().toUtc();
    final existing = _slots[key];

    if (existing != null && !now.isBefore(existing.expiresAt)) {
      _slots.remove(key);
    }

    final active = _slots[key];
    if (active == null) {
      _slots[key] = _MemorySlot(
        fingerprint: fingerprint,
        expiresAt: now.add(ttl),
        completer: Completer<IdempotencyRecord?>(),
      );
      return const IdempotencyReserveResult.acquired();
    }

    if (!SecurityUtils.constantTimeEquals(active.fingerprint, fingerprint)) {
      return const IdempotencyReserveResult.payloadMismatch();
    }

    final completed = active.completed;
    if (completed != null) {
      return IdempotencyReserveResult.replay(completed);
    }

    return IdempotencyReserveResult.inFlight(
      inFlightFuture: active.completer?.future,
    );
  }

  @override
  Future<void> complete(
    String key,
    IdempotencyRecord record, {
    required Duration ttl,
  }) async {
    final now = _clock().toUtc();
    final existing = _slots[key];
    if (existing != null) {
      existing
        ..completed = record
        ..expiresAt = now.add(ttl);
      final completer = existing.completer;
      existing.completer = null;
      if (completer != null && !completer.isCompleted) {
        completer.complete(record);
      }
      return;
    }

    _slots[key] = _MemorySlot(
      fingerprint: record.fingerprint,
      expiresAt: now.add(ttl),
    )..completed = record;
  }

  @override
  Future<void> release(String key) async {
    final removed = _slots.remove(key);
    final completer = removed?.completer;
    if (completer != null && !completer.isCompleted) {
      completer.complete(null);
    }
  }
}

/// Distributed-ready [IdempotencyStore] storing completed JSON snapshots in any
/// [CacheAdapter] (for example [MemoryCache] or a Redis adapter), paired with
/// per-key local in-flight tracking.
class CacheIdempotencyStore implements IdempotencyStore {
  /// Creates a [CacheIdempotencyStore] writing entries under [keyPrefix].
  CacheIdempotencyStore(
    this.cache, {
    this.keyPrefix = 'zest:idempotency:',
  });

  /// Backing cache adapter.
  final CacheAdapter cache;

  /// Key prefix isolating idempotency records from other cached values.
  final String keyPrefix;

  final Map<String,
          ({String fingerprint, Completer<IdempotencyRecord?> completer})>
      _inFlight = <String,
          ({String fingerprint, Completer<IdempotencyRecord?> completer})>{};

  String _cacheKey(String key) => '$keyPrefix$key';

  @override
  Future<IdempotencyReserveResult> tryReserve(
    String key,
    String fingerprint, {
    required Duration ttl,
  }) async {
    final activeInFlight = _inFlight[key];
    if (activeInFlight != null) {
      if (!SecurityUtils.constantTimeEquals(
        activeInFlight.fingerprint,
        fingerprint,
      )) {
        return const IdempotencyReserveResult.payloadMismatch();
      }
      return IdempotencyReserveResult.inFlight(
        inFlightFuture: activeInFlight.completer.future,
      );
    }

    final completer = Completer<IdempotencyRecord?>();
    _inFlight[key] = (fingerprint: fingerprint, completer: completer);

    try {
      final raw = await cache.get<Map<String, dynamic>>(_cacheKey(key));
      if (raw != null) {
        final record = IdempotencyRecord.fromJson(raw);
        // Clean local reservation now that a cached entry already existed.
        _finishLocalInFlight(key, record);
        if (!SecurityUtils.constantTimeEquals(
          record.fingerprint,
          fingerprint,
        )) {
          return const IdempotencyReserveResult.payloadMismatch();
        }
        return IdempotencyReserveResult.replay(record);
      }
      return const IdempotencyReserveResult.acquired();
    } catch (_) {
      _finishLocalInFlight(key, null);
      rethrow;
    }
  }

  @override
  Future<void> complete(
    String key,
    IdempotencyRecord record, {
    required Duration ttl,
  }) async {
    try {
      await cache.set<Map<String, dynamic>>(
        _cacheKey(key),
        record.toJson(),
        ttl: ttl,
      );
    } finally {
      _finishLocalInFlight(key, record);
    }
  }

  @override
  Future<void> release(String key) async {
    _finishLocalInFlight(key, null);
  }

  void _finishLocalInFlight(String key, IdempotencyRecord? record) {
    final removed = _inFlight.remove(key);
    if (removed != null && !removed.completer.isCompleted) {
      removed.completer.complete(record);
    }
  }
}

/// Enforces request idempotency via the `Idempotency-Key` header for mutating
/// HTTP methods (`POST`, `PUT`, `PATCH`, `DELETE`), replaying cached responses
/// with `X-Idempotency-Replayed: true`, rejecting payload mismatches with `409`,
/// and guarding concurrent duplicate in-flight attempts cleanly.
ZestMiddleware idempotencyMiddleware({
  IdempotencyStore? store,
  String headerName = 'idempotency-key',
  String replayHeaderName = 'x-idempotency-replayed',
  Duration ttl = const Duration(hours: 24),
  bool required = false,
  Set<String> methods = const <String>{'POST', 'PUT', 'PATCH', 'DELETE'},
  bool waitForInFlight = false,
  bool cacheServerErrors = false,
  DateTime Function()? clock,
}) {
  final normalizedMethods =
      methods.map((String m) => m.trim().toUpperCase()).toSet();
  final fallbackStore = InMemoryIdempotencyStore(clock: clock);
  final nowClock = clock ?? DateTime.now;

  return (ZestRequest request, ZestNext next) async {
    if (!normalizedMethods.contains(request.method.toUpperCase())) {
      return next(request);
    }

    final rawKey = request.header(headerName)?.trim();
    if (rawKey == null || rawKey.isEmpty) {
      if (required) {
        throw BadRequestException(
          message: 'Missing required $headerName header.',
          code: 'MISSING_IDEMPOTENCY_KEY',
        );
      }
      return next(request);
    }

    final bodyBytes = await request.readBytes();
    final fingerprint = _computeFingerprint(
      method: request.method,
      uri: request.uri,
      bodyBytes: bodyBytes,
    );

    final effectiveStore =
        store ?? request.container.tryGet<IdempotencyStore>() ?? fallbackStore;
    final storeKey = '${request.method.toUpperCase()}:${request.path}:$rawKey';

    final reservation = await effectiveStore.tryReserve(
      storeKey,
      fingerprint,
      ttl: ttl,
    );

    switch (reservation.status) {
      case IdempotencyReserveStatus.payloadMismatch:
        throw ConflictException(
          message:
              'Idempotency key "$rawKey" was already used with a different request payload.',
          code: 'IDEMPOTENCY_PAYLOAD_MISMATCH',
        );

      case IdempotencyReserveStatus.replay:
        return reservation.record!
            .toReplayResponse(replayHeaderName: replayHeaderName);

      case IdempotencyReserveStatus.inFlight:
        if (waitForInFlight && reservation.inFlightFuture != null) {
          final completed = await reservation.inFlightFuture;
          if (completed != null) {
            return completed.toReplayResponse(
              replayHeaderName: replayHeaderName,
            );
          }
        }
        throw ConflictException(
          message:
              'A request with idempotency key "$rawKey" is already in progress.',
          code: 'IDEMPOTENCY_IN_FLIGHT',
        );

      case IdempotencyReserveStatus.acquired:
        try {
          final response = await Future<ZestResponse>.sync(() => next(request));
          if (!cacheServerErrors &&
              response.statusCode >= HttpStatus.internalServerError) {
            await effectiveStore.release(storeKey);
            return response;
          }

          final responseBytes = await response.collectBodyBytes();
          final recordedHeaders = <String, List<String>>{
            for (final entry in response.headers.entries)
              entry.key.toLowerCase(): entry.value,
          };
          final contentType = response.contentType;
          if (contentType != null &&
              !recordedHeaders.containsKey(HttpHeaders.contentTypeHeader)) {
            recordedHeaders[HttpHeaders.contentTypeHeader] = <String>[
              contentType,
            ];
          }

          final record = IdempotencyRecord(
            fingerprint: fingerprint,
            statusCode: response.statusCode,
            headers: recordedHeaders,
            bodyBytes: responseBytes,
            contentType: contentType,
            createdAt: nowClock().toUtc(),
          );
          await effectiveStore.complete(storeKey, record, ttl: ttl);
          return record.toResponse();
        } catch (_) {
          await effectiveStore.release(storeKey);
          rethrow;
        }
    }
  };
}

String _computeFingerprint({
  required String method,
  required Uri uri,
  required Uint8List bodyBytes,
}) {
  final header = '${method.toUpperCase()} ${uri.path}'
      '${uri.hasQuery ? '?${uri.query}' : ''}\n';
  final headerBytes = utf8.encode(header);
  final combined = Uint8List(headerBytes.length + bodyBytes.length)
    ..setRange(0, headerBytes.length, headerBytes)
    ..setRange(
        headerBytes.length, headerBytes.length + bodyBytes.length, bodyBytes);
  return SecurityUtils.sha256Hex(combined);
}
