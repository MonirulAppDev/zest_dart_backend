import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../http/request.dart';
import '../middleware/middleware.dart';
import '../security/security_toolkit.dart';
import 'jwt_service.dart';
import 'rbac.dart';

/// Immutable representation of a persisted API key credential and its grants.
@immutable
class ApiKeyRecord {
  /// Creates an [ApiKeyRecord].
  ApiKeyRecord({
    required this.id,
    required this.principalId,
    required this.keyHash,
    this.keyPrefix,
    Iterable<String> roles = const <String>[],
    Iterable<String> permissions = const <String>[],
    this.expiresAt,
    this.revoked = false,
    Map<String, dynamic> metadata = const <String, dynamic>{},
  })  : roles = Set<String>.unmodifiable(roles),
        permissions = Set<String>.unmodifiable(permissions),
        metadata = Map<String, dynamic>.unmodifiable(metadata);

  /// Stable API key identifier (for audit logs or revocation).
  final String id;

  /// Subject/service identifier attached to [AuthPrincipal.id].
  final String principalId;

  /// Cryptographic SHA-256 hex digest of the raw secret API key.
  final String keyHash;

  /// Optional non-secret key prefix enabling O(1) prefix lookup prior to
  /// constant-time hash verification.
  final String? keyPrefix;

  /// Roles granted to callers authenticating with this key.
  final Set<String> roles;

  /// Permissions/scopes granted to callers authenticating with this key.
  final Set<String> permissions;

  /// Optional expiration timestamp (UTC), or `null` for non-expiring keys.
  final DateTime? expiresAt;

  /// Whether this key has been explicitly revoked.
  final bool revoked;

  /// Optional arbitrary metadata exposed inside `principal.claims.extra`.
  final Map<String, dynamic> metadata;

  /// Returns `true` if this key is expired at [now].
  bool isExpiredAt(DateTime now) {
    final expiry = expiresAt;
    return expiry != null && !now.toUtc().isBefore(expiry.toUtc());
  }

  /// Returns `true` if this key is neither revoked nor expired now.
  bool get isActive => !revoked && !isExpiredAt(DateTime.now());

  /// Returns a copy of this record with updated fields (e.g. [revoked]).
  ApiKeyRecord copyWith({
    bool? revoked,
    DateTime? expiresAt,
    Iterable<String>? roles,
    Iterable<String>? permissions,
  }) {
    return ApiKeyRecord(
      id: id,
      principalId: principalId,
      keyHash: keyHash,
      keyPrefix: keyPrefix,
      roles: roles ?? this.roles,
      permissions: permissions ?? this.permissions,
      expiresAt: expiresAt ?? this.expiresAt,
      revoked: revoked ?? this.revoked,
      metadata: metadata,
    );
  }

  /// Converts this record into a standard [AuthPrincipal] compatible with
  /// [requireRoles], [requirePermissions], and [requirePolicy].
  AuthPrincipal toPrincipal() {
    return AuthPrincipal(
      id: principalId,
      roles: roles,
      permissions: permissions,
      claims: JwtClaims(
        subject: principalId,
        tokenType: 'api_key',
        roles: roles.toList(growable: false),
        permissions: permissions.toList(growable: false),
        extra: <String, dynamic>{
          ...metadata,
          'apiKeyId': id,
          if (keyPrefix != null) 'apiKeyPrefix': keyPrefix,
        },
      ),
    );
  }
}

/// Persistence contract validating API keys and returning matching
/// [ApiKeyRecord] metadata without exposing plaintext secrets.
abstract interface class ApiKeyStore {
  /// Looks up and constant-time verifies [rawKey], returning its matching
  /// [ApiKeyRecord] (including revoked/expired state so middleware can emit
  /// specific `401` codes) or `null` if unknown.
  Future<ApiKeyRecord?> authenticate(String rawKey);
}

/// In-memory [ApiKeyStore] supporting prefixed key issuance, hash-only storage,
/// constant-time verification, and instant revocation.
class InMemoryApiKeyStore implements ApiKeyStore {
  final Map<String, ApiKeyRecord> _byId = <String, ApiKeyRecord>{};
  final Map<String, ApiKeyRecord> _byPrefix = <String, ApiKeyRecord>{};
  final Map<String, ApiKeyRecord> _byHash = <String, ApiKeyRecord>{};

  /// Issues a fresh prefixed API key (`<prefixTag>_<id>.<secret>`), stores
  /// its SHA-256 hash internally, and returns the raw secret once for delivery.
  String issueKey({
    required String principalId,
    String prefixTag = 'zest',
    Iterable<String> roles = const <String>[],
    Iterable<String> permissions = const <String>[],
    DateTime? expiresAt,
    Map<String, dynamic> metadata = const <String, dynamic>{},
    int secretByteLength = 24,
  }) {
    final keyId = SecurityUtils.generateSecureToken(
      byteLength: 6,
      urlSafe: false,
    );
    final prefix = '${prefixTag}_$keyId';
    final secret = SecurityUtils.generateSecureToken(
      byteLength: secretByteLength,
      urlSafe: true,
    );
    final rawKey = '$prefix.$secret';

    registerHashedKey(
      ApiKeyRecord(
        id: keyId,
        principalId: principalId,
        keyHash: SecurityUtils.sha256StringHex(rawKey),
        keyPrefix: prefix,
        roles: roles,
        permissions: permissions,
        expiresAt: expiresAt,
        metadata: metadata,
      ),
    );
    return rawKey;
  }

  /// Registers a caller-provided plaintext [rawKey] by hashing it immediately.
  void registerPlaintextKey({
    required String id,
    required String rawKey,
    required String principalId,
    String? keyPrefix,
    Iterable<String> roles = const <String>[],
    Iterable<String> permissions = const <String>[],
    DateTime? expiresAt,
    bool revoked = false,
    Map<String, dynamic> metadata = const <String, dynamic>{},
  }) {
    registerHashedKey(
      ApiKeyRecord(
        id: id,
        principalId: principalId,
        keyHash: SecurityUtils.sha256StringHex(rawKey),
        keyPrefix: keyPrefix,
        roles: roles,
        permissions: permissions,
        expiresAt: expiresAt,
        revoked: revoked,
        metadata: metadata,
      ),
    );
  }

  /// Stores a pre-hashed [record] directly in this store.
  void registerHashedKey(ApiKeyRecord record) {
    _byId[record.id] = record;
    _byHash[record.keyHash] = record;
    final prefix = record.keyPrefix;
    if (prefix != null && prefix.isNotEmpty) {
      _byPrefix[prefix] = record;
    }
  }

  /// Marks the API key with [id] as revoked; returns `true` if found.
  bool revokeById(String id) {
    final existing = _byId[id];
    if (existing == null) {
      return false;
    }
    registerHashedKey(existing.copyWith(revoked: true));
    return true;
  }

  /// Marks the API key matching [prefix] as revoked; returns `true` if found.
  bool revokeByPrefix(String prefix) {
    final existing = _byPrefix[prefix];
    if (existing == null) {
      return false;
    }
    registerHashedKey(existing.copyWith(revoked: true));
    return true;
  }

  @override
  Future<ApiKeyRecord?> authenticate(String rawKey) async {
    final trimmed = rawKey.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    final candidateHash = SecurityUtils.sha256StringHex(trimmed);
    final dotIndex = trimmed.indexOf('.');
    if (dotIndex > 0) {
      final prefix = trimmed.substring(0, dotIndex);
      final byPrefix = _byPrefix[prefix];
      if (byPrefix != null) {
        return SecurityUtils.constantTimeEquals(byPrefix.keyHash, candidateHash)
            ? byPrefix
            : null;
      }
    }

    final byHash = _byHash[candidateHash];
    if (byHash == null) {
      return null;
    }
    return SecurityUtils.constantTimeEquals(byHash.keyHash, candidateHash)
        ? byHash
        : null;
  }
}

/// Middleware authenticating requests via [headerName] (default `x-api-key`)
/// or `Authorization: <authorizationScheme> <key>` against [store], attaching
/// an [AuthPrincipal] onto [ZestRequest] and syncing [ZestContext.userId].
ZestMiddleware apiKeyMiddleware({
  required ApiKeyStore store,
  String headerName = 'x-api-key',
  bool acceptAuthorizationHeader = true,
  String authorizationScheme = 'ApiKey',
  bool optional = false,
  DateTime Function()? clock,
}) {
  final nowClock = clock ?? DateTime.now;
  final expectedSchemeLower = authorizationScheme.trim().toLowerCase();

  return (ZestRequest request, ZestNext next) async {
    final rawKey = _extractApiKey(
      request,
      headerName: headerName,
      acceptAuthorizationHeader: acceptAuthorizationHeader,
      expectedSchemeLower: expectedSchemeLower,
    );

    if (rawKey == null) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'Missing API key.',
        code: 'MISSING_API_KEY',
      );
    }

    final record = await store.authenticate(rawKey);
    if (record == null) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'Invalid API key.',
        code: 'INVALID_API_KEY',
      );
    }

    if (record.revoked) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'API key has been revoked.',
        code: 'API_KEY_REVOKED',
      );
    }

    if (record.isExpiredAt(nowClock())) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'API key has expired.',
        code: 'API_KEY_EXPIRED',
      );
    }

    final principal = record.toPrincipal();
    request.setValue<AuthPrincipal>(
      ZestRequestAuthExtension.principalContextKey,
      principal,
    );
    ZestContext.current?.userId = principal.id;

    return next(request);
  };
}

String? _extractApiKey(
  ZestRequest request, {
  required String headerName,
  required bool acceptAuthorizationHeader,
  required String expectedSchemeLower,
}) {
  final direct = request.header(headerName)?.trim();
  if (direct != null && direct.isNotEmpty) {
    return direct;
  }
  if (!acceptAuthorizationHeader) {
    return null;
  }
  final auth = request.header('authorization')?.trim();
  if (auth == null || auth.isEmpty) {
    return null;
  }
  final spaceIdx = auth.indexOf(' ');
  if (spaceIdx <= 0) {
    return null;
  }
  final scheme = auth.substring(0, spaceIdx).toLowerCase();
  if (scheme != expectedSchemeLower) {
    return null;
  }
  final token = auth.substring(spaceIdx + 1).trim();
  return token.isEmpty ? null : token;
}
