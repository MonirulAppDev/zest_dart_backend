import 'package:meta/meta.dart';

import '../cache/cache_store.dart';
import '../core/exceptions.dart';
import '../security/security_toolkit.dart';
import 'jwt_service.dart';

/// Thrown when an incoming token or its rotation family has been revoked or
/// flagged for refresh-token reuse (`401 Unauthorized`).
@immutable
class RevokedTokenException extends UnauthorizedException {
  /// Creates a [RevokedTokenException].
  RevokedTokenException({
    super.message = 'Token has been revoked.',
    super.code = 'TOKEN_REVOKED',
    super.details,
    super.cause,
  });
}

/// Persistence contract tracking revoked JWT IDs (`jti`) and compromised
/// refresh-token families (`familyId`).
abstract interface class TokenRevocationStore {
  /// Marks token [jti] as revoked for an optional [ttl] duration.
  Future<void> revokeToken(String jti, {Duration? ttl});

  /// Returns `true` if token [jti] is currently revoked.
  Future<bool> isTokenRevoked(String jti);

  /// Marks an entire token [familyId] as compromised/revoked for an optional
  /// [ttl] duration.
  Future<void> revokeFamily(String familyId, {Duration? ttl});

  /// Returns `true` if token [familyId] has been revoked.
  Future<bool> isFamilyRevoked(String familyId);
}

/// TTL-aware in-memory [TokenRevocationStore] suitable for single-node
/// deployments and deterministic tests.
class InMemoryTokenRevocationStore implements TokenRevocationStore {
  /// Creates an [InMemoryTokenRevocationStore] with optional [clock] override.
  InMemoryTokenRevocationStore({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, DateTime?> _revokedTokens = <String, DateTime?>{};
  final Map<String, DateTime?> _revokedFamilies = <String, DateTime?>{};

  @override
  Future<void> revokeToken(String jti, {Duration? ttl}) async {
    _revokedTokens[jti] = _computeExpiry(ttl);
  }

  @override
  Future<bool> isTokenRevoked(String jti) async =>
      _checkAndPrune(_revokedTokens, jti);

  @override
  Future<void> revokeFamily(String familyId, {Duration? ttl}) async {
    _revokedFamilies[familyId] = _computeExpiry(ttl);
  }

  @override
  Future<bool> isFamilyRevoked(String familyId) async =>
      _checkAndPrune(_revokedFamilies, familyId);

  DateTime? _computeExpiry(Duration? ttl) {
    if (ttl == null) {
      return null;
    }
    return _clock().toUtc().add(ttl);
  }

  bool _checkAndPrune(Map<String, DateTime?> store, String key) {
    if (!store.containsKey(key)) {
      return false;
    }
    final expiry = store[key];
    if (expiry != null && !_clock().toUtc().isBefore(expiry)) {
      store.remove(key);
      return false;
    }
    return true;
  }
}

/// Distributed-ready [TokenRevocationStore] backed by any [CacheAdapter] (for
/// example [MemoryCache] or a Redis/Valkey adapter).
class CacheTokenRevocationStore implements TokenRevocationStore {
  /// Creates a [CacheTokenRevocationStore] writing keys under [keyPrefix].
  const CacheTokenRevocationStore(
    this.cache, {
    this.keyPrefix = 'zest:revoked:',
  });

  /// Backing cache adapter.
  final CacheAdapter cache;

  /// Key prefix isolating revocation records from general cache keys.
  final String keyPrefix;

  @override
  Future<void> revokeToken(String jti, {Duration? ttl}) =>
      cache.set<bool>('${keyPrefix}jti:$jti', true, ttl: ttl);

  @override
  Future<bool> isTokenRevoked(String jti) =>
      cache.exists('${keyPrefix}jti:$jti');

  @override
  Future<void> revokeFamily(String familyId, {Duration? ttl}) =>
      cache.set<bool>('${keyPrefix}family:$familyId', true, ttl: ttl);

  @override
  Future<bool> isFamilyRevoked(String familyId) =>
      cache.exists('${keyPrefix}family:$familyId');
}

/// Access + refresh token pair enriched with unique `jti` and [familyId]
/// tracking metadata.
@immutable
class ManagedTokenPair extends TokenPair {
  /// Creates a [ManagedTokenPair].
  const ManagedTokenPair({
    required super.accessToken,
    required super.refreshToken,
    required super.accessExpiresAt,
    required super.refreshExpiresAt,
    required this.accessJti,
    required this.refreshJti,
    required this.familyId,
  });

  /// Unique JWT ID (`jti`) embedded in [accessToken].
  final String accessJti;

  /// Unique JWT ID (`jti`) embedded in [refreshToken].
  final String refreshJti;

  /// Token rotation family identifier shared across rotated pairs.
  final String familyId;
}

/// Manages access + refresh token issuance, single-use refresh token rotation
/// with family-wide replay detection, and immediate token revocation.
class RefreshTokenService {
  /// Creates a [RefreshTokenService] using [jwtService] and [revocationStore].
  RefreshTokenService({
    required this.jwtService,
    TokenRevocationStore? revocationStore,
    this.accessTtl = const Duration(minutes: 15),
    this.refreshTtl = const Duration(days: 7),
    this.familyClaimKey = 'familyId',
    String Function()? idGenerator,
  })  : revocationStore = revocationStore ?? InMemoryTokenRevocationStore(),
        _idGenerator = idGenerator ??
            (() => SecurityUtils.generateSecureToken(byteLength: 16));

  /// Underlying JWT signing and signature-verification service.
  final JwtService jwtService;

  /// Store tracking revoked `jti` tokens and compromised `familyId` chains.
  final TokenRevocationStore revocationStore;

  /// Default lifetime for newly issued access tokens.
  final Duration accessTtl;

  /// Default lifetime for newly issued refresh tokens.
  final Duration refreshTtl;

  /// Custom claim key storing the rotation family ID inside JWT payloads.
  final String familyClaimKey;

  final String Function() _idGenerator;

  DateTime _nowUtc() =>
      (jwtService.config.clock?.call() ?? DateTime.now()).toUtc();

  /// Issues a new [ManagedTokenPair] carrying unique `jti` IDs and a shared
  /// [familyId] (generated automatically if omitted).
  Future<ManagedTokenPair> issueTokenPair({
    required String subject,
    List<String> roles = const <String>[],
    List<String> permissions = const <String>[],
    Map<String, dynamic> claims = const <String, dynamic>{},
    String? familyId,
    Duration? accessTtl,
    Duration? refreshTtl,
  }) async {
    final effectiveAccessTtl = accessTtl ?? this.accessTtl;
    final effectiveRefreshTtl = refreshTtl ?? this.refreshTtl;
    final effectiveFamilyId = familyId ?? _idGenerator();
    final accessJti = _idGenerator();
    final refreshJti = _idGenerator();
    final now = _nowUtc();

    final enrichedClaims = <String, dynamic>{
      ...claims,
      familyClaimKey: effectiveFamilyId,
    };

    final accessToken = jwtService.signToken(
      subject: subject,
      roles: roles,
      permissions: permissions,
      claims: enrichedClaims,
      expiresIn: effectiveAccessTtl,
      jwtId: accessJti,
      tokenType: 'access',
    );

    final refreshToken = jwtService.signToken(
      subject: subject,
      roles: roles,
      permissions: permissions,
      claims: enrichedClaims,
      expiresIn: effectiveRefreshTtl,
      jwtId: refreshJti,
      tokenType: 'refresh',
    );

    return ManagedTokenPair(
      accessToken: accessToken,
      refreshToken: refreshToken,
      accessExpiresAt: now.add(effectiveAccessTtl),
      refreshExpiresAt: now.add(effectiveRefreshTtl),
      accessJti: accessJti,
      refreshJti: refreshJti,
      familyId: effectiveFamilyId,
    );
  }

  /// Verifies and consumes [refreshToken], revoking its `jti` and issuing a new
  /// rotated [ManagedTokenPair] in the same token family.
  ///
  /// If an already-revoked or previously rotated refresh token is replayed, the
  /// entire token family is immediately invalidated in [revocationStore] and
  /// [RevokedTokenException] (`TOKEN_REUSE_DETECTED`) is thrown (`401`).
  Future<ManagedTokenPair> rotateRefreshToken(
    String refreshToken, {
    Duration? accessTtl,
    Duration? refreshTtl,
  }) async {
    final claims = jwtService.verifyToken(refreshToken);
    if (claims.tokenType != null && claims.tokenType != 'refresh') {
      throw UnauthorizedException(
        message: 'Expected a refresh token.',
        code: 'INVALID_TOKEN_TYPE',
      );
    }

    final jti = claims.jwtId;
    if (jti == null || jti.isEmpty) {
      throw UnauthorizedException(
        message: 'Refresh token is missing required jti claim.',
        code: 'INVALID_TOKEN_CLAIMS',
      );
    }

    final rawFamily = claims.extra[familyClaimKey];
    final familyId =
        rawFamily is String && rawFamily.isNotEmpty ? rawFamily : null;
    final remainingTtl =
        _remainingLifetime(claims.expiresAt, refreshTtl ?? this.refreshTtl);

    if (familyId != null && await revocationStore.isFamilyRevoked(familyId)) {
      throw RevokedTokenException(
        message: 'Token family has been revoked due to refresh token reuse.',
        code: 'TOKEN_REUSE_DETECTED',
      );
    }

    if (await revocationStore.isTokenRevoked(jti)) {
      if (familyId != null) {
        await revocationStore.revokeFamily(familyId, ttl: remainingTtl);
      }
      throw RevokedTokenException(
        message:
            'Refresh token reuse detected; token family has been invalidated.',
        code: 'TOKEN_REUSE_DETECTED',
      );
    }

    await revocationStore.revokeToken(jti, ttl: remainingTtl);

    final preservedClaims = Map<String, dynamic>.of(claims.extra)
      ..remove(familyClaimKey);

    return issueTokenPair(
      subject: claims.subject,
      roles: claims.roles,
      permissions: claims.permissions,
      claims: preservedClaims,
      familyId: familyId,
      accessTtl: accessTtl,
      refreshTtl: refreshTtl,
    );
  }

  /// Verifies an access token signature/claims and ensures neither its `jti`
  /// nor its `familyId` has been revoked.
  Future<JwtClaims> verifyAccessToken(String accessToken) async {
    final claims = jwtService.verifyToken(accessToken);
    if (claims.tokenType == 'refresh') {
      throw UnauthorizedException(
        message: 'Refresh tokens cannot be used as access tokens.',
        code: 'INVALID_TOKEN_TYPE',
      );
    }
    final family = claims.extra[familyClaimKey];
    if (family is String &&
        family.isNotEmpty &&
        await revocationStore.isFamilyRevoked(family)) {
      throw RevokedTokenException(
        message: 'Token family has been revoked.',
        code: 'TOKEN_REUSE_DETECTED',
      );
    }
    final jti = claims.jwtId;
    if (jti != null &&
        jti.isNotEmpty &&
        await revocationStore.isTokenRevoked(jti)) {
      throw RevokedTokenException();
    }
    return claims;
  }

  /// Immediately revokes token [jti] with optional [ttl].
  Future<void> revokeToken(String jti, {Duration? ttl}) =>
      revocationStore.revokeToken(jti, ttl: ttl);

  /// Immediately revokes an entire [familyId] chain with optional [ttl].
  Future<void> revokeFamily(String familyId, {Duration? ttl}) =>
      revocationStore.revokeFamily(familyId, ttl: ttl);

  /// Verifies [jwt] and revokes its `jti` for its remaining lifetime (if still
  /// valid). Silently returns if [jwt] is already expired or missing `jti`.
  Future<void> revokeJwt(String jwt) async {
    try {
      final claims = jwtService.verifyToken(jwt);
      final jti = claims.jwtId;
      if (jti != null && jti.isNotEmpty) {
        final remaining = _remainingLifetime(claims.expiresAt, refreshTtl);
        await revocationStore.revokeToken(jti, ttl: remaining);
      }
    } on UnauthorizedException {
      // Already invalid/expired tokens require no revocation write.
    }
  }

  /// Returns `true` when [jti] has been revoked.
  Future<bool> isRevoked(String jti) => revocationStore.isTokenRevoked(jti);

  Duration _remainingLifetime(DateTime? expiresAt, Duration fallback) {
    if (expiresAt == null) {
      return fallback;
    }
    final remaining = expiresAt.difference(_nowUtc());
    return remaining > Duration.zero ? remaining : const Duration(seconds: 1);
  }
}
