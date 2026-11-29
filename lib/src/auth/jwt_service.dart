import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../validation/dto.dart';
import 'password_hasher.dart';

/// Supported cryptographic JWT signing and verification algorithms.
enum JwtAlgorithm {
  /// HMAC using SHA-256 (`HS256`).
  hs256('HS256'),

  /// RSASSA-PKCS1-v1_5 using SHA-256 (`RS256`).
  rs256('RS256'),

  /// ECDSA using P-256 and SHA-256 (`ES256`).
  es256('ES256');

  const JwtAlgorithm(this.value);

  /// Standard JOSE `alg` header identifier.
  final String value;
}

/// Configuration for [JwtService] token signing and strict verification.
@immutable
class JwtConfig {
  /// Creates a [JwtConfig].
  const JwtConfig({
    this.algorithm = JwtAlgorithm.hs256,
    this.secret,
    this.publicKeyPem,
    this.privateKeyPem,
    this.rsaPublicKey,
    this.rsaPrivateKey,
    this.ecPublicKey,
    this.ecPrivateKey,
    this.issuer,
    this.audience,
    this.keyId,
    this.defaultExpiresIn = const Duration(minutes: 15),
    this.clockSkew = const Duration(seconds: 30),
    this.clock,
  });

  /// Creates an `HS256` symmetric HMAC-SHA256 configuration.
  const JwtConfig.hs256({
    required String this.secret,
    this.issuer,
    this.audience,
    this.keyId,
    this.defaultExpiresIn = const Duration(minutes: 15),
    this.clockSkew = const Duration(seconds: 30),
    this.clock,
  })  : algorithm = JwtAlgorithm.hs256,
        publicKeyPem = null,
        privateKeyPem = null,
        rsaPublicKey = null,
        rsaPrivateKey = null,
        ecPublicKey = null,
        ecPrivateKey = null;

  /// Creates an `RS256` RSA-SHA256 configuration from PEM keys or key objects.
  const JwtConfig.rs256({
    this.publicKeyPem,
    this.privateKeyPem,
    this.rsaPublicKey,
    this.rsaPrivateKey,
    this.issuer,
    this.audience,
    this.keyId,
    this.defaultExpiresIn = const Duration(minutes: 15),
    this.clockSkew = const Duration(seconds: 30),
    this.clock,
  })  : algorithm = JwtAlgorithm.rs256,
        secret = null,
        ecPublicKey = null,
        ecPrivateKey = null;

  /// Creates an `ES256` ECDSA P-256 SHA-256 configuration from PEM keys or key
  /// objects.
  const JwtConfig.es256({
    this.publicKeyPem,
    this.privateKeyPem,
    this.ecPublicKey,
    this.ecPrivateKey,
    this.issuer,
    this.audience,
    this.keyId,
    this.defaultExpiresIn = const Duration(minutes: 15),
    this.clockSkew = const Duration(seconds: 30),
    this.clock,
  })  : algorithm = JwtAlgorithm.es256,
        secret = null,
        rsaPublicKey = null,
        rsaPrivateKey = null;

  /// Active JWT signature algorithm.
  final JwtAlgorithm algorithm;

  /// Shared symmetric secret used for `HS256`.
  final String? secret;

  /// PEM-encoded public key used to verify `RS256` or `ES256` tokens.
  final String? publicKeyPem;

  /// PEM-encoded private key used to sign `RS256` or `ES256` tokens.
  final String? privateKeyPem;

  /// Optional parsed [RsaPublicKey] for `RS256` verification.
  final RsaPublicKey? rsaPublicKey;

  /// Optional parsed [RsaPrivateKey] for `RS256` signing and verification.
  final RsaPrivateKey? rsaPrivateKey;

  /// Optional parsed [EcPublicKey] for `ES256` verification.
  final EcPublicKey? ecPublicKey;

  /// Optional parsed [EcPrivateKey] for `ES256` signing and verification.
  final EcPrivateKey? ecPrivateKey;

  /// Expected `iss` claim (also written to signed tokens when configured).
  final String? issuer;

  /// Expected `aud` claim (also written to signed tokens when configured).
  final String? audience;

  /// Optional `kid` JOSE header written on signed tokens.
  final String? keyId;

  /// Default lifetime when `expiresIn` is omitted in [JwtService.signToken].
  final Duration defaultExpiresIn;

  /// Allowed clock skew leeway for `exp` and `nbf` validation.
  final Duration clockSkew;

  /// Optional clock override for deterministic testing.
  final DateTime Function()? clock;
}

/// Verified JWT claims extracted from a validated token.
@immutable
class JwtClaims {
  /// Creates a [JwtClaims] instance.
  JwtClaims({
    required this.subject,
    this.issuer,
    List<String> audience = const <String>[],
    this.issuedAt,
    this.expiresAt,
    this.notBefore,
    this.jwtId,
    this.tokenType,
    List<String> roles = const <String>[],
    List<String> permissions = const <String>[],
    Map<String, dynamic> extra = const <String, dynamic>{},
  })  : audience = List<String>.unmodifiable(audience),
        roles = List<String>.unmodifiable(roles),
        permissions = List<String>.unmodifiable(permissions),
        extra = Map<String, dynamic>.unmodifiable(extra);

  /// Subject (`sub`) claim identifying the principal.
  final String subject;

  /// Issuer (`iss`) claim.
  final String? issuer;

  /// Normalized audience (`aud`) claim list.
  final List<String> audience;

  /// Issued-at (`iat`) timestamp.
  final DateTime? issuedAt;

  /// Expiration (`exp`) timestamp.
  final DateTime? expiresAt;

  /// Not-before (`nbf`) timestamp.
  final DateTime? notBefore;

  /// Unique token ID (`jti`).
  final String? jwtId;

  /// Token type marker (`'access'`, `'refresh'`, etc.).
  final String? tokenType;

  /// Role claims extracted from `roles`.
  final List<String> roles;

  /// Permission claims extracted from `permissions`.
  final List<String> permissions;

  /// Additional non-standard claims contained in the token payload.
  final Map<String, dynamic> extra;
}

/// Access + refresh token pair returned by [JwtService.issueTokenPair].
@immutable
class TokenPair implements ZestSerializable {
  /// Creates a [TokenPair].
  const TokenPair({
    required this.accessToken,
    required this.refreshToken,
    required this.accessExpiresAt,
    required this.refreshExpiresAt,
  });

  /// Signed short-lived access token.
  final String accessToken;

  /// Signed long-lived refresh token.
  final String refreshToken;

  /// Access token expiration timestamp (UTC).
  final DateTime accessExpiresAt;

  /// Refresh token expiration timestamp (UTC).
  final DateTime refreshExpiresAt;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'tokenType': 'Bearer',
        'accessExpiresAt': accessExpiresAt.toIso8601String(),
        'refreshExpiresAt': refreshExpiresAt.toIso8601String(),
      };
}

/// Pure-Dart, zero-reflection JWT signing and verification service supporting
/// `HS256`, `RS256`, and `ES256`.
class JwtService {
  /// Creates a [JwtService] from [config].
  JwtService(this.config) {
    _validateAndResolveKeys();
  }

  static const Set<String> _standardKeys = <String>{
    'sub',
    'iss',
    'aud',
    'iat',
    'exp',
    'nbf',
    'jti',
    'tokenType',
    'roles',
    'permissions',
  };

  /// Configuration governing algorithms, keys, and claim checks.
  final JwtConfig config;

  List<int>? _hsSecretBytes;
  RsaPublicKey? _rsaPublicKey;
  RsaPrivateKey? _rsaPrivateKey;
  EcPublicKey? _ecPublicKey;
  EcPrivateKey? _ecPrivateKey;

  DateTime _nowUtc() => (config.clock?.call() ?? DateTime.now()).toUtc();

  void _validateAndResolveKeys() {
    switch (config.algorithm) {
      case JwtAlgorithm.hs256:
        final secret = config.secret;
        if (secret == null || secret.isEmpty) {
          throw ArgumentError('HS256 JwtConfig requires a non-empty secret.');
        }
        _hsSecretBytes = utf8.encode(secret);
      case JwtAlgorithm.rs256:
        _rsaPrivateKey = config.rsaPrivateKey ??
            (config.privateKeyPem == null
                ? null
                : RsaPrivateKey.fromPem(config.privateKeyPem!));
        _rsaPublicKey = config.rsaPublicKey ??
            (config.publicKeyPem == null
                ? _rsaPrivateKey?.toPublicKey()
                : RsaPublicKey.fromPem(config.publicKeyPem!));
        if (_rsaPublicKey == null && _rsaPrivateKey == null) {
          throw ArgumentError(
            'RS256 JwtConfig requires at least a public or private key.',
          );
        }
      case JwtAlgorithm.es256:
        _ecPrivateKey = config.ecPrivateKey ??
            (config.privateKeyPem == null
                ? null
                : EcPrivateKey.fromPem(config.privateKeyPem!));
        _ecPublicKey = config.ecPublicKey ??
            (config.publicKeyPem == null
                ? _ecPrivateKey?.publicKey
                : EcPublicKey.fromPem(config.publicKeyPem!));
        if (_ecPublicKey == null && _ecPrivateKey == null) {
          throw ArgumentError(
            'ES256 JwtConfig requires at least a public or private key.',
          );
        }
    }
  }

  /// Signs a JWT carrying [subject], [roles], [permissions], and custom
  /// [claims].
  String signToken({
    required String subject,
    List<String> roles = const <String>[],
    List<String> permissions = const <String>[],
    Map<String, dynamic> claims = const <String, dynamic>{},
    Duration? expiresIn,
    Duration? notBeforeOffset,
    String? jwtId,
    String? tokenType,
  }) {
    if (subject.isEmpty) {
      throw ArgumentError.value(subject, 'subject', 'Subject cannot be empty.');
    }

    final now = _nowUtc();
    final ttl = expiresIn ?? config.defaultExpiresIn;
    final exp = now.add(ttl);

    final header = <String, dynamic>{
      'alg': config.algorithm.value,
      'typ': 'JWT',
      if (config.keyId != null) 'kid': config.keyId,
    };

    final payload = <String, dynamic>{
      ...claims,
      'sub': subject,
      'iat': now.millisecondsSinceEpoch ~/ 1000,
      'exp': exp.millisecondsSinceEpoch ~/ 1000,
      if (notBeforeOffset != null)
        'nbf': now.add(notBeforeOffset).millisecondsSinceEpoch ~/ 1000,
      if (config.issuer != null) 'iss': config.issuer,
      if (config.audience != null) 'aud': config.audience,
      if (jwtId != null) 'jti': jwtId,
      if (tokenType != null) 'tokenType': tokenType,
      if (roles.isNotEmpty) 'roles': roles,
      if (permissions.isNotEmpty) 'permissions': permissions,
    };

    final encodedHeader = _encodeJsonSegment(header);
    final encodedPayload = _encodeJsonSegment(payload);
    final signingInput = '$encodedHeader.$encodedPayload';
    final signature = _signBytes(utf8.encode(signingInput));
    return '$signingInput.${_encodeBase64UrlNoPad(signature)}';
  }

  /// Issues a matched [TokenPair] containing an access token and refresh token.
  TokenPair issueTokenPair({
    required String subject,
    List<String> roles = const <String>[],
    List<String> permissions = const <String>[],
    Map<String, dynamic> claims = const <String, dynamic>{},
    Duration accessTtl = const Duration(minutes: 15),
    Duration refreshTtl = const Duration(days: 7),
  }) {
    final now = _nowUtc();
    final accessToken = signToken(
      subject: subject,
      roles: roles,
      permissions: permissions,
      claims: claims,
      expiresIn: accessTtl,
      tokenType: 'access',
    );
    final refreshToken = signToken(
      subject: subject,
      expiresIn: refreshTtl,
      tokenType: 'refresh',
    );
    return TokenPair(
      accessToken: accessToken,
      refreshToken: refreshToken,
      accessExpiresAt: now.add(accessTtl),
      refreshExpiresAt: now.add(refreshTtl),
    );
  }

  /// Strictly verifies [token] signature, `alg`, `exp`, `nbf`, `iss`, and `aud`
  /// claims, returning parsed [JwtClaims] or throwing [UnauthorizedException].
  JwtClaims verifyToken(String token) {
    final parts = token.split('.');
    if (parts.length != 3 ||
        parts[0].isEmpty ||
        parts[1].isEmpty ||
        parts[2].isEmpty) {
      throw UnauthorizedException(
        message: 'Malformed JWT token.',
        code: 'INVALID_TOKEN',
      );
    }

    final header = _decodeJsonSegment(parts[0]);
    final alg = header['alg'];
    if (alg is! String || alg == 'none' || alg != config.algorithm.value) {
      throw UnauthorizedException(
        message: 'Invalid or unsupported JWT algorithm.',
        code: 'INVALID_TOKEN_ALGORITHM',
      );
    }

    // Never trust embedded JWK/JKU headers.
    final signingInputBytes = utf8.encode('${parts[0]}.${parts[1]}');
    final signatureBytes = _decodeBase64UrlSegment(parts[2]);

    if (!_verifySignatureBytes(signingInputBytes, signatureBytes)) {
      throw UnauthorizedException(
        message: 'Invalid JWT signature.',
        code: 'INVALID_TOKEN_SIGNATURE',
      );
    }

    final payload = _decodeJsonSegment(parts[1]);
    return validateClaimsPayload(
      payload,
      expectedIssuer: config.issuer,
      expectedAudiences:
          config.audience == null ? null : <String>{config.audience!},
      clockSkew: config.clockSkew,
      nowUtc: _nowUtc(),
    );
  }

  /// Validates standard JWT claims (`sub`, `exp`, `nbf`, `iss`, `aud`) on a
  /// decoded [payload] map and constructs [JwtClaims].
  static JwtClaims validateClaimsPayload(
    Map<String, dynamic> payload, {
    String? expectedIssuer,
    Set<String>? expectedAudiences,
    Duration clockSkew = const Duration(seconds: 30),
    DateTime? nowUtc,
  }) {
    final now = (nowUtc ?? DateTime.now()).toUtc();

    final subject = payload['sub'];
    if (subject is! String || subject.isEmpty) {
      throw UnauthorizedException(
        message: 'JWT token is missing a valid subject.',
        code: 'INVALID_TOKEN_CLAIMS',
      );
    }

    final issuer = payload['iss'];
    if (expectedIssuer != null && issuer != expectedIssuer) {
      throw UnauthorizedException(
        message: 'JWT issuer mismatch.',
        code: 'INVALID_TOKEN_ISSUER',
      );
    }

    final audiences = _parseStringOrList(payload['aud']);
    if (expectedAudiences != null &&
        !audiences.any(expectedAudiences.contains)) {
      throw UnauthorizedException(
        message: 'JWT audience mismatch.',
        code: 'INVALID_TOKEN_AUDIENCE',
      );
    }

    final exp = _parseEpochSeconds(payload['exp'], 'exp');
    if (exp != null && !now.isBefore(exp.add(clockSkew))) {
      throw UnauthorizedException(
        message: 'JWT token has expired.',
        code: 'TOKEN_EXPIRED',
      );
    }

    final nbf = _parseEpochSeconds(payload['nbf'], 'nbf');
    if (nbf != null && now.add(clockSkew).isBefore(nbf)) {
      throw UnauthorizedException(
        message: 'JWT token is not active yet.',
        code: 'TOKEN_NOT_ACTIVE',
      );
    }

    final iat = _parseEpochSeconds(payload['iat'], 'iat');
    final jti = payload['jti'] as String?;
    final tokenType = payload['tokenType'] as String?;
    final roles = _parseStringOrList(payload['roles']);
    final permissions = _parseStringOrList(payload['permissions']);

    final extra = <String, dynamic>{};
    for (final entry in payload.entries) {
      if (!_standardKeys.contains(entry.key)) {
        extra[entry.key] = entry.value;
      }
    }

    return JwtClaims(
      subject: subject,
      issuer: issuer is String ? issuer : null,
      audience: audiences,
      issuedAt: iat,
      expiresAt: exp,
      notBefore: nbf,
      jwtId: jti,
      tokenType: tokenType,
      roles: roles,
      permissions: permissions,
      extra: extra,
    );
  }

  /// Verifies an asymmetric JWT (`RS256` or `ES256`) using an explicitly
  /// provided [RsaPublicKey] or [EcPublicKey] — used by trusted JWKS verifiers.
  static bool verifyAsymmetricSignature({
    required String algorithm,
    required List<int> signingInputBytes,
    required List<int> signatureBytes,
    RsaPublicKey? rsaPublicKey,
    EcPublicKey? ecPublicKey,
  }) {
    if (algorithm == JwtAlgorithm.rs256.value && rsaPublicKey != null) {
      return rsaPublicKey.verifySha256(signingInputBytes, signatureBytes);
    }
    if (algorithm == JwtAlgorithm.es256.value && ecPublicKey != null) {
      return ecPublicKey.verifySha256(signingInputBytes, signatureBytes);
    }
    return false;
  }

  /// Decodes a Base64URL-encoded JSON segment cleanly, throwing
  /// [UnauthorizedException] if malformed.
  static Map<String, dynamic> decodeJsonSegment(String segment) =>
      _decodeJsonSegment(segment);

  /// Decodes a Base64URL segment cleanly, throwing [UnauthorizedException] if
  /// malformed.
  static Uint8List decodeBase64UrlSegment(String segment) =>
      _decodeBase64UrlSegment(segment);

  List<int> _signBytes(List<int> input) {
    switch (config.algorithm) {
      case JwtAlgorithm.hs256:
        return Hmac(sha256, _hsSecretBytes!).convert(input).bytes;
      case JwtAlgorithm.rs256:
        final priv = _rsaPrivateKey;
        if (priv == null) {
          throw StateError(
            'Cannot sign RS256 token without a configured private key.',
          );
        }
        return priv.signSha256(input);
      case JwtAlgorithm.es256:
        final priv = _ecPrivateKey;
        if (priv == null) {
          throw StateError(
            'Cannot sign ES256 token without a configured private key.',
          );
        }
        return priv.signSha256(input);
    }
  }

  bool _verifySignatureBytes(List<int> input, List<int> signature) {
    switch (config.algorithm) {
      case JwtAlgorithm.hs256:
        final expected = Hmac(sha256, _hsSecretBytes!).convert(input).bytes;
        return constantTimeEquals(expected, signature);
      case JwtAlgorithm.rs256:
        final pub = _rsaPublicKey;
        if (pub == null) {
          return false;
        }
        return pub.verifySha256(input, signature);
      case JwtAlgorithm.es256:
        final pub = _ecPublicKey;
        if (pub == null) {
          return false;
        }
        return pub.verifySha256(input, signature);
    }
  }

  static String _encodeJsonSegment(Map<String, dynamic> json) {
    return _encodeBase64UrlNoPad(utf8.encode(jsonEncode(json)));
  }

  static String _encodeBase64UrlNoPad(List<int> bytes) {
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static Uint8List _decodeBase64UrlSegment(String segment) {
    try {
      return base64Url.decode(base64Url.normalize(segment));
    } on FormatException {
      throw UnauthorizedException(
        message: 'Invalid Base64URL JWT segment.',
        code: 'INVALID_TOKEN',
      );
    }
  }

  static Map<String, dynamic> _decodeJsonSegment(String segment) {
    final bytes = _decodeBase64UrlSegment(segment);
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) {
        throw UnauthorizedException(
          message: 'JWT segment must decode to a JSON object.',
          code: 'INVALID_TOKEN',
        );
      }
      return decoded;
    } on FormatException {
      throw UnauthorizedException(
        message: 'Malformed JSON in JWT segment.',
        code: 'INVALID_TOKEN',
      );
    }
  }

  static DateTime? _parseEpochSeconds(Object? value, String claimName) {
    if (value == null) {
      return null;
    }
    if (value is! num) {
      throw UnauthorizedException(
        message: 'Invalid numeric claim "$claimName".',
        code: 'INVALID_TOKEN_CLAIMS',
      );
    }
    return DateTime.fromMillisecondsSinceEpoch(
      (value * 1000).round(),
      isUtc: true,
    );
  }

  static List<String> _parseStringOrList(Object? value) {
    if (value is String && value.isNotEmpty) {
      return <String>[value];
    }
    if (value is List<dynamic>) {
      return value.whereType<String>().toList(growable: false);
    }
    return const <String>[];
  }
}

/// RSA public key supporting `RS256` (RSASSA-PKCS1-v1_5 SHA-256) signature
/// verification from PEM (SPKI / PKCS#1) or JWK.
@immutable
class RsaPublicKey {
  /// Creates an [RsaPublicKey] from [modulus] (`n`) and [exponent] (`e`).
  const RsaPublicKey({
    required this.modulus,
    required this.exponent,
  });

  /// Parses an [RsaPublicKey] from a PEM string (`PUBLIC KEY` or
  /// `RSA PUBLIC KEY`).
  factory RsaPublicKey.fromPem(String pem) {
    final (:label, :bytes) = _decodePem(pem);
    final root = _Asn1Reader(bytes).readSequence();
    if (label == 'RSA PUBLIC KEY') {
      final r = _Asn1Reader(root);
      return RsaPublicKey(modulus: r.readInteger(), exponent: r.readInteger());
    }
    // SPKI: SEQUENCE { AlgorithmIdentifier, BIT STRING }
    final r = _Asn1Reader(root);
    r.readSequence(); // AlgorithmIdentifier
    final bitString = r.readBitString();
    final inner = _Asn1Reader(_Asn1Reader(bitString).readSequence());
    return RsaPublicKey(
      modulus: inner.readInteger(),
      exponent: inner.readInteger(),
    );
  }

  /// Parses an [RsaPublicKey] from a trusted JWK map (`kty: 'RSA'`, `n`, `e`).
  factory RsaPublicKey.fromJwk(Map<String, dynamic> jwk) {
    if (jwk['kty'] != 'RSA') {
      throw ArgumentError('Expected RSA JWK, got ${jwk['kty']}.');
    }
    final nBytes = JwtService.decodeBase64UrlSegment(jwk['n'] as String);
    final eBytes = JwtService.decodeBase64UrlSegment(jwk['e'] as String);
    return RsaPublicKey(
      modulus: _bytesToBigInt(nBytes),
      exponent: _bytesToBigInt(eBytes),
    );
  }

  // ASN.1 DigestInfo prefix for SHA-256 (RFC 8017 Section 9.2).
  static const List<int> _sha256DigestInfoPrefix = <int>[
    0x30,
    0x31,
    0x30,
    0x0d,
    0x06,
    0x09,
    0x60,
    0x86,
    0x48,
    0x01,
    0x65,
    0x03,
    0x04,
    0x02,
    0x01,
    0x05,
    0x00,
    0x04,
    0x20,
  ];

  /// RSA modulus (`n`).
  final BigInt modulus;

  /// RSA public exponent (`e`).
  final BigInt exponent;

  /// Verifies an `RS256` signature over [message] bytes.
  bool verifySha256(List<int> message, List<int> signature) {
    final k = (modulus.bitLength + 7) ~/ 8;
    if (signature.length != k || k < 62) {
      return false;
    }
    final sigInt = _bytesToBigInt(signature);
    if (sigInt >= modulus) {
      return false;
    }
    final emInt = sigInt.modPow(exponent, modulus);
    final em = _bigIntToBytes(emInt, k);
    final expected = _buildPkcs1V15Sha256Em(message, k);
    return constantTimeEquals(em, expected);
  }

  static Uint8List _buildPkcs1V15Sha256Em(List<int> message, int k) {
    final digest = sha256.convert(message).bytes;
    final tLen = _sha256DigestInfoPrefix.length + digest.length;
    final psLen = k - tLen - 3;
    final em = Uint8List(k);
    em[0] = 0x00;
    em[1] = 0x01;
    em.fillRange(2, 2 + psLen, 0xFF);
    em[2 + psLen] = 0x00;
    em.setRange(3 + psLen, 3 + psLen + _sha256DigestInfoPrefix.length,
        _sha256DigestInfoPrefix);
    em.setRange(3 + psLen + _sha256DigestInfoPrefix.length, k, digest);
    return em;
  }
}

/// RSA private key supporting `RS256` signing and verification from PEM
/// (PKCS#1 or PKCS#8).
@immutable
class RsaPrivateKey {
  /// Creates an [RsaPrivateKey].
  const RsaPrivateKey({
    required this.modulus,
    required this.publicExponent,
    required this.privateExponent,
  });

  /// Parses an [RsaPrivateKey] from a PEM string (`RSA PRIVATE KEY` or
  /// `PRIVATE KEY`).
  factory RsaPrivateKey.fromPem(String pem) {
    final (:label, :bytes) = _decodePem(pem);
    var pkcs1Bytes = bytes;
    if (label == 'PRIVATE KEY') {
      // PKCS#8: SEQUENCE { version, AlgorithmIdentifier, OCTET STRING }
      final r = _Asn1Reader(_Asn1Reader(bytes).readSequence());
      r.readInteger(); // version
      r.readSequence(); // AlgorithmIdentifier
      pkcs1Bytes = r.readOctetString();
    }
    final r = _Asn1Reader(_Asn1Reader(pkcs1Bytes).readSequence());
    r.readInteger(); // version
    final n = r.readInteger();
    final e = r.readInteger();
    final d = r.readInteger();
    return RsaPrivateKey(
      modulus: n,
      publicExponent: e,
      privateExponent: d,
    );
  }

  /// RSA modulus (`n`).
  final BigInt modulus;

  /// RSA public exponent (`e`).
  final BigInt publicExponent;

  /// RSA private exponent (`d`).
  final BigInt privateExponent;

  /// Derives the corresponding [RsaPublicKey].
  RsaPublicKey toPublicKey() =>
      RsaPublicKey(modulus: modulus, exponent: publicExponent);

  /// Signs [message] using RSASSA-PKCS1-v1_5 SHA-256 (`RS256`).
  Uint8List signSha256(List<int> message) {
    final k = (modulus.bitLength + 7) ~/ 8;
    final em = RsaPublicKey._buildPkcs1V15Sha256Em(message, k);
    final m = _bytesToBigInt(em);
    final s = m.modPow(privateExponent, modulus);
    return _bigIntToBytes(s, k);
  }
}

/// ECDSA P-256 (`secp256r1`) public key supporting `ES256` verification from
/// PEM (SPKI) or JWK.
@immutable
class EcPublicKey {
  /// Creates an [EcPublicKey] from coordinates ([x], [y]) and validates that
  /// the point lies on the P-256 curve.
  EcPublicKey({
    required this.x,
    required this.y,
  }) {
    if (!_P256.isOnCurve(x, y)) {
      throw ArgumentError('EC point does not lie on P-256 curve.');
    }
  }

  /// Parses a P-256 [EcPublicKey] from a PEM SPKI `PUBLIC KEY`.
  factory EcPublicKey.fromPem(String pem) {
    final (:bytes, label: _) = _decodePem(pem);
    final r = _Asn1Reader(_Asn1Reader(bytes).readSequence());
    r.readSequence(); // AlgorithmIdentifier
    final pointBytes = r.readBitString();
    if (pointBytes.length != 65 || pointBytes[0] != 0x04) {
      throw const FormatException(
        'Expected uncompressed P-256 EC public key point.',
      );
    }
    return EcPublicKey(
      x: _bytesToBigInt(pointBytes.sublist(1, 33)),
      y: _bytesToBigInt(pointBytes.sublist(33, 65)),
    );
  }

  /// Parses a P-256 [EcPublicKey] from a trusted JWK (`kty: 'EC'`,
  /// `crv: 'P-256'`, `x`, `y`).
  factory EcPublicKey.fromJwk(Map<String, dynamic> jwk) {
    if (jwk['kty'] != 'EC' || jwk['crv'] != 'P-256') {
      throw ArgumentError(
        'Expected EC P-256 JWK, got kty=${jwk['kty']}, crv=${jwk['crv']}.',
      );
    }
    final xBytes = JwtService.decodeBase64UrlSegment(jwk['x'] as String);
    final yBytes = JwtService.decodeBase64UrlSegment(jwk['y'] as String);
    return EcPublicKey(
      x: _bytesToBigInt(xBytes),
      y: _bytesToBigInt(yBytes),
    );
  }

  /// Curve point X coordinate.
  final BigInt x;

  /// Curve point Y coordinate.
  final BigInt y;

  /// Verifies a 64-byte IEEE P1363 (`r || s`) `ES256` signature over [message].
  bool verifySha256(List<int> message, List<int> signature) {
    if (signature.length != 64) {
      return false;
    }
    final r = _bytesToBigInt(signature.sublist(0, 32));
    final s = _bytesToBigInt(signature.sublist(32, 64));
    if (r < BigInt.one || r >= _P256.n || s < BigInt.one || s >= _P256.n) {
      return false;
    }

    final z = _bytesToBigInt(sha256.convert(message).bytes);
    final w = s.modInverse(_P256.n);
    final u1 = (z * w) % _P256.n;
    final u2 = (r * w) % _P256.n;

    final p1 = _P256.scalarMult(u1, _P256.gx, _P256.gy);
    final p2 = _P256.scalarMult(u2, x, y);
    final sum = _P256.addAffine(p1, p2);
    if (sum == null) {
      return false;
    }
    return (sum.$1 % _P256.n) == r;
  }
}

/// ECDSA P-256 private key supporting deterministic RFC 6979 `ES256` signing
/// from PEM (`EC PRIVATE KEY` or `PRIVATE KEY`) or raw scalar.
@immutable
class EcPrivateKey {
  /// Creates an [EcPrivateKey] from secret scalar [d] and optional [publicKey].
  EcPrivateKey({
    required this.d,
    EcPublicKey? publicKey,
  }) : publicKey = publicKey ?? _derivePublicKey(d) {
    if (d < BigInt.one || d >= _P256.n) {
      throw ArgumentError('EC P-256 private scalar out of range.');
    }
  }

  /// Parses an [EcPrivateKey] from a PEM string (`EC PRIVATE KEY` SEC 1 or
  /// `PRIVATE KEY` PKCS#8).
  factory EcPrivateKey.fromPem(String pem) {
    final (:label, :bytes) = _decodePem(pem);
    var sec1Bytes = bytes;
    if (label == 'PRIVATE KEY') {
      final r = _Asn1Reader(_Asn1Reader(bytes).readSequence());
      r.readInteger(); // version
      r.readSequence(); // AlgorithmIdentifier
      sec1Bytes = r.readOctetString();
    }
    final r = _Asn1Reader(_Asn1Reader(sec1Bytes).readSequence());
    r.readInteger(); // version
    final dBytes = r.readOctetString();
    final d = _bytesToBigInt(dBytes);
    return EcPrivateKey(d: d);
  }

  /// Secret scalar `d` (`1 <= d < n`).
  final BigInt d;

  /// Derived or explicit public key corresponding to [d].
  final EcPublicKey publicKey;

  static EcPublicKey _derivePublicKey(BigInt d) {
    final point = _P256.scalarMult(d, _P256.gx, _P256.gy)!;
    return EcPublicKey(x: point.$1, y: point.$2);
  }

  /// Signs [message] deterministically (RFC 6979) and returns 64-byte `r || s`.
  Uint8List signSha256(List<int> message) {
    final h1 = sha256.convert(message).bytes;
    final z = _bytesToBigInt(h1);
    final xBytes = _bigIntToBytes(d, 32);
    final h1Bits = _bigIntToBytes(z % _P256.n, 32);

    var v = Uint8List(32)..fillRange(0, 32, 0x01);
    var k = Uint8List(32);

    void updateKv(List<int> extra, int marker) {
      final macInput = <int>[...v, marker, ...extra];
      k = Uint8List.fromList(Hmac(sha256, k).convert(macInput).bytes);
      v = Uint8List.fromList(Hmac(sha256, k).convert(v).bytes);
    }

    updateKv(<int>[...xBytes, ...h1Bits], 0x00);
    updateKv(<int>[...xBytes, ...h1Bits], 0x01);

    while (true) {
      v = Uint8List.fromList(Hmac(sha256, k).convert(v).bytes);
      final candidate = _bytesToBigInt(v);
      if (candidate >= BigInt.one && candidate < _P256.n) {
        final q = _P256.scalarMult(candidate, _P256.gx, _P256.gy);
        if (q != null) {
          final r = q.$1 % _P256.n;
          if (r != BigInt.zero) {
            final s = (candidate.modInverse(_P256.n) * (z + r * d)) % _P256.n;
            if (s != BigInt.zero) {
              final sig = Uint8List(64);
              sig.setRange(0, 32, _bigIntToBytes(r, 32));
              sig.setRange(32, 64, _bigIntToBytes(s, 32));
              return sig;
            }
          }
        }
      }
      updateKv(const <int>[], 0x00);
    }
  }
}

/// Pure-Dart NIST P-256 (`secp256r1`) elliptic curve arithmetic using Jacobian
/// coordinates for fast single-inverse scalar multiplication.
abstract final class _P256 {
  static final BigInt p = BigInt.parse(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
    radix: 16,
  );
  static final BigInt a = p - BigInt.from(3);
  static final BigInt b = BigInt.parse(
    '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
    radix: 16,
  );
  static final BigInt gx = BigInt.parse(
    '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
    radix: 16,
  );
  static final BigInt gy = BigInt.parse(
    '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
    radix: 16,
  );
  static final BigInt n = BigInt.parse(
    'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
    radix: 16,
  );

  static bool isOnCurve(BigInt x, BigInt y) {
    if (x < BigInt.zero || x >= p || y < BigInt.zero || y >= p) {
      return false;
    }
    final lhs = (y * y) % p;
    final rhs = (x * x * x + a * x + b) % p;
    return lhs == rhs;
  }

  static (BigInt, BigInt)? scalarMult(BigInt k, BigInt x, BigInt y) {
    if (k == BigInt.zero) {
      return null;
    }
    var rx = BigInt.zero;
    var ry = BigInt.one;
    var rz = BigInt.zero; // Z == 0 denotes infinity.

    var qx = x;
    var qy = y;
    var qz = BigInt.one;

    var scalar = k;
    while (scalar > BigInt.zero) {
      if (scalar.isOdd) {
        (rx, ry, rz) = _addJacobian(rx, ry, rz, qx, qy, qz);
      }
      (qx, qy, qz) = _doubleJacobian(qx, qy, qz);
      scalar >>= 1;
    }

    return _toAffine(rx, ry, rz);
  }

  static (BigInt, BigInt)? addAffine(
    (BigInt, BigInt)? p1,
    (BigInt, BigInt)? p2,
  ) {
    if (p1 == null) {
      return p2;
    }
    if (p2 == null) {
      return p1;
    }
    final (rx, ry, rz) = _addJacobian(
      p1.$1,
      p1.$2,
      BigInt.one,
      p2.$1,
      p2.$2,
      BigInt.one,
    );
    return _toAffine(rx, ry, rz);
  }

  static (BigInt, BigInt)? _toAffine(BigInt x, BigInt y, BigInt z) {
    if (z == BigInt.zero) {
      return null;
    }
    final zInv = z.modInverse(p);
    final zInv2 = (zInv * zInv) % p;
    final zInv3 = (zInv2 * zInv) % p;
    return ((x * zInv2) % p, (y * zInv3) % p);
  }

  static (BigInt, BigInt, BigInt) _doubleJacobian(
    BigInt x1,
    BigInt y1,
    BigInt z1,
  ) {
    if (z1 == BigInt.zero || y1 == BigInt.zero) {
      return (BigInt.zero, BigInt.one, BigInt.zero);
    }
    final y1Sq = (y1 * y1) % p;
    final s = (BigInt.from(4) * x1 * y1Sq) % p;
    final z1Sq = (z1 * z1) % p;
    final m = (BigInt.from(3) * (x1 - z1Sq) * (x1 + z1Sq)) % p;
    final x3 = (m * m - BigInt.two * s) % p;
    final y1Fourth = (y1Sq * y1Sq) % p;
    final y3 = (m * (s - x3) - BigInt.from(8) * y1Fourth) % p;
    final z3 = (BigInt.two * y1 * z1) % p;
    return (x3, y3, z3);
  }

  static (BigInt, BigInt, BigInt) _addJacobian(
    BigInt x1,
    BigInt y1,
    BigInt z1,
    BigInt x2,
    BigInt y2,
    BigInt z2,
  ) {
    if (z1 == BigInt.zero) {
      return (x2, y2, z2);
    }
    if (z2 == BigInt.zero) {
      return (x1, y1, z1);
    }

    final z1Sq = (z1 * z1) % p;
    final z2Sq = (z2 * z2) % p;
    final u1 = (x1 * z2Sq) % p;
    final u2 = (x2 * z1Sq) % p;
    final s1 = (y1 * z2 * z2Sq) % p;
    final s2 = (y2 * z1 * z1Sq) % p;

    if (u1 == u2) {
      if (s1 != s2) {
        return (BigInt.zero, BigInt.one, BigInt.zero);
      }
      return _doubleJacobian(x1, y1, z1);
    }

    final h = (u2 - u1) % p;
    final r = (s2 - s1) % p;
    final h2 = (h * h) % p;
    final h3 = (h * h2) % p;
    final u1h2 = (u1 * h2) % p;

    final x3 = (r * r - h3 - BigInt.two * u1h2) % p;
    final y3 = (r * (u1h2 - x3) - s1 * h3) % p;
    final z3 = (h * z1 * z2) % p;
    return (x3, y3, z3);
  }
}

({String label, Uint8List bytes}) _decodePem(String pem) {
  final match = RegExp(
    r'-----BEGIN ([A-Z0-9 ]+)-----([^-]+)-----END \1-----',
  ).firstMatch(pem.trim());
  if (match == null) {
    throw const FormatException('Invalid PEM block.');
  }
  final label = match.group(1)!;
  final body = match.group(2)!.replaceAll(RegExp(r'\s+'), '');
  return (label: label, bytes: base64.decode(body));
}

final class _Asn1Reader {
  _Asn1Reader(this.bytes);

  final Uint8List bytes;
  int _offset = 0;

  Uint8List readSequence() => _readTag(0x30);
  Uint8List readOctetString() => _readTag(0x04);

  Uint8List readBitString() {
    final content = _readTag(0x03);
    if (content.isEmpty) {
      throw const FormatException('Empty ASN.1 BIT STRING.');
    }
    return Uint8List.sublistView(content, 1);
  }

  BigInt readInteger() {
    final content = _readTag(0x02);
    return _bytesToBigInt(content);
  }

  Uint8List _readTag(int expectedTag) {
    if (_offset >= bytes.length) {
      throw const FormatException('Unexpected end of ASN.1 DER stream.');
    }
    final tag = bytes[_offset++];
    if (tag != expectedTag) {
      throw FormatException(
        'Unexpected ASN.1 tag: expected 0x${expectedTag.toRadixString(16)}, '
        'got 0x${tag.toRadixString(16)}.',
      );
    }
    final length = _readLength();
    if (_offset + length > bytes.length) {
      throw const FormatException('ASN.1 DER length exceeds buffer.');
    }
    final slice = Uint8List.sublistView(bytes, _offset, _offset + length);
    _offset += length;
    return slice;
  }

  int _readLength() {
    final first = bytes[_offset++];
    if (first < 0x80) {
      return first;
    }
    final numBytes = first & 0x7F;
    if (numBytes == 0 || _offset + numBytes > bytes.length) {
      throw const FormatException('Invalid ASN.1 DER length encoding.');
    }
    var length = 0;
    for (var i = 0; i < numBytes; i++) {
      length = (length << 8) | bytes[_offset++];
    }
    return length;
  }
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte);
  }
  return result;
}

Uint8List _bigIntToBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xFF)).toInt();
    v >>= 8;
  }
  return out;
}
