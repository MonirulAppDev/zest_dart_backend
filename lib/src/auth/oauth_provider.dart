import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../validation/dto.dart';
import 'jwt_service.dart';

/// Normalized user profile returned after OAuth 2.0 code exchange or OIDC ID
/// token verification.
@immutable
class OAuthUserProfile implements ZestSerializable {
  /// Creates an [OAuthUserProfile].
  OAuthUserProfile({
    required this.provider,
    required this.providerUserId,
    this.email,
    this.emailVerified = false,
    this.name,
    this.pictureUrl,
    Map<String, dynamic> rawClaims = const <String, dynamic>{},
  }) : rawClaims = Map<String, dynamic>.unmodifiable(rawClaims);

  /// Provider identifier (for example `'google'` or `'apple'`).
  final String provider;

  /// Unique subject ID (`sub`) issued by the provider.
  final String providerUserId;

  /// User email address, if provided and permitted by scopes.
  final String? email;

  /// Whether the provider verified ownership of [email].
  final bool emailVerified;

  /// User display name, if available.
  final String? name;

  /// User avatar URL, if available.
  final String? pictureUrl;

  /// Unmodifiable map of raw verified claims from the provider.
  final Map<String, dynamic> rawClaims;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'provider': provider,
        'providerUserId': providerUserId,
        if (email != null) 'email': email,
        'emailVerified': emailVerified,
        if (name != null) 'name': name,
        if (pictureUrl != null) 'pictureUrl': pictureUrl,
      };
}

/// Outgoing HTTP request used by [OAuthHttpExecutor].
@immutable
class OAuthHttpRequest {
  /// Creates an [OAuthHttpRequest].
  const OAuthHttpRequest({
    required this.method,
    required this.uri,
    this.headers = const <String, String>{},
    this.body,
  });

  /// HTTP method (`'GET'`, `'POST'`).
  final String method;

  /// Target endpoint URI.
  final Uri uri;

  /// Request headers.
  final Map<String, String> headers;

  /// Optional UTF-8 request body.
  final String? body;
}

/// HTTP response returned by [OAuthHttpExecutor].
@immutable
class OAuthHttpResponse {
  /// Creates an [OAuthHttpResponse].
  const OAuthHttpResponse({
    required this.statusCode,
    required this.body,
    this.headers = const <String, String>{},
  });

  /// HTTP status code.
  final int statusCode;

  /// Response body text.
  final String body;

  /// Response headers.
  final Map<String, String> headers;
}

/// Injectable HTTP transport callback enabling deterministic OAuth testing
/// without live network calls.
typedef OAuthHttpExecutor = Future<OAuthHttpResponse> Function(
  OAuthHttpRequest request,
);

/// Optional custom ID token verification hook for OAuth providers.
typedef OAuthIdTokenVerifier = FutureOr<OAuthUserProfile> Function(
  String idToken, {
  String? expectedNonce,
});

/// Base OAuth 2.0 / OIDC provider supporting authorization URL construction,
/// form-encoded code exchange, and strict JWKS-backed ID token verification.
abstract class OAuthProvider {
  /// Creates an [OAuthProvider].
  OAuthProvider({
    required this.clientId,
    required this.redirectUri,
    required this.tokenEndpoint,
    required this.jwksUri,
    required Set<String> trustedIssuers,
    OAuthHttpExecutor? httpExecutor,
    OAuthIdTokenVerifier? idTokenVerifier,
    this.jwksCacheTtl = const Duration(hours: 1),
    this.clock,
  })  : trustedIssuers = Set<String>.unmodifiable(trustedIssuers),
        _httpExecutor = httpExecutor ?? _defaultHttpExecutor,
        _customIdTokenVerifier = idTokenVerifier;

  /// OAuth client / Services ID (`aud`).
  final String clientId;

  /// Registered callback redirect URI.
  final Uri redirectUri;

  /// Token exchange endpoint URI.
  final Uri tokenEndpoint;

  /// Provider JWKS public key discovery URI.
  final Uri jwksUri;

  /// Trusted `iss` claim values for this provider.
  final Set<String> trustedIssuers;

  /// How long fetched JWKS keys are cached before re-fetching.
  final Duration jwksCacheTtl;

  /// Optional clock override for testing.
  final DateTime Function()? clock;

  final OAuthHttpExecutor _httpExecutor;
  final OAuthIdTokenVerifier? _customIdTokenVerifier;

  List<Map<String, dynamic>>? _cachedJwks;
  DateTime? _jwksFetchedAt;

  /// Canonical provider name (`'google'`, `'apple'`, etc.).
  String get providerName;

  /// Builds the provider's OAuth 2.0 / OIDC authorization redirect URL.
  Uri buildAuthorizationUrl({
    required String state,
    String? nonce,
    List<String>? scopes,
  });

  /// Exchanges an authorization [code] for tokens and verifies the provider ID
  /// token, returning a normalized [OAuthUserProfile].
  Future<OAuthUserProfile> exchangeCode(String code);

  /// Verifies an OIDC [idToken] against trusted provider JWKS keys (never
  /// trusting embedded JOSE `jwk` headers), validates `iss`, `aud`, `exp`, `nbf`,
  /// and optional [expectedNonce], and returns a normalized [OAuthUserProfile].
  Future<OAuthUserProfile> verifyIdToken(
    String idToken, {
    String? expectedNonce,
  }) async {
    final customVerifier = _customIdTokenVerifier;
    if (customVerifier != null) {
      return customVerifier(idToken, expectedNonce: expectedNonce);
    }

    final parts = idToken.split('.');
    if (parts.length != 3 ||
        parts[0].isEmpty ||
        parts[1].isEmpty ||
        parts[2].isEmpty) {
      throw UnauthorizedException(
        message: 'Malformed OIDC ID token.',
        code: 'INVALID_ID_TOKEN',
      );
    }

    final header = JwtService.decodeJsonSegment(parts[0]);
    final alg = header['alg'];
    if (alg != JwtAlgorithm.rs256.value && alg != JwtAlgorithm.es256.value) {
      throw UnauthorizedException(
        message: 'Unsupported OIDC ID token algorithm.',
        code: 'INVALID_ID_TOKEN',
      );
    }

    final kid = header['kid'] as String?;
    final jwk = await _findTrustedJwk(kid: kid, alg: alg as String);
    if (jwk == null) {
      throw UnauthorizedException(
        message: 'No matching trusted provider public key for ID token.',
        code: 'INVALID_ID_TOKEN',
      );
    }

    final signingInput = utf8.encode('${parts[0]}.${parts[1]}');
    final signature = JwtService.decodeBase64UrlSegment(parts[2]);
    final verified = _verifyWithJwk(
      alg: alg,
      jwk: jwk,
      signingInput: signingInput,
      signature: signature,
    );

    if (!verified) {
      throw UnauthorizedException(
        message: 'Invalid OIDC ID token signature.',
        code: 'INVALID_ID_TOKEN',
      );
    }

    final payload = JwtService.decodeJsonSegment(parts[1]);
    final issuer = payload['iss'];
    if (issuer is! String || !trustedIssuers.contains(issuer)) {
      throw UnauthorizedException(
        message: 'Untrusted OIDC ID token issuer.',
        code: 'INVALID_ID_TOKEN_ISSUER',
      );
    }

    JwtService.validateClaimsPayload(
      payload,
      expectedAudiences: <String>{clientId},
      nowUtc: (clock?.call() ?? DateTime.now()).toUtc(),
    );

    if (expectedNonce != null && payload['nonce'] != expectedNonce) {
      throw UnauthorizedException(
        message: 'OIDC ID token nonce mismatch.',
        code: 'INVALID_ID_TOKEN_NONCE',
      );
    }

    return profileFromClaims(payload);
  }

  /// Extracts a normalized [OAuthUserProfile] from verified OIDC [claims].
  @protected
  OAuthUserProfile profileFromClaims(Map<String, dynamic> claims) {
    final verifiedRaw = claims['email_verified'];
    final emailVerified = verifiedRaw == true || verifiedRaw == 'true';

    return OAuthUserProfile(
      provider: providerName,
      providerUserId: claims['sub'] as String,
      email: claims['email'] as String?,
      emailVerified: emailVerified,
      name: claims['name'] as String?,
      pictureUrl: claims['picture'] as String?,
      rawClaims: claims,
    );
  }

  /// Executes a form-urlencoded `POST` request to [tokenEndpoint] and decodes
  /// the JSON token response map.
  @protected
  Future<Map<String, dynamic>> postTokenRequest(
    Map<String, String> formParams,
  ) async {
    final encodedBody = formParams.entries
        .map(
          (MapEntry<String, String> e) => '${Uri.encodeQueryComponent(e.key)}='
              '${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');

    final response = await _httpExecutor(
      OAuthHttpRequest(
        method: 'POST',
        uri: tokenEndpoint,
        headers: const <String, String>{
          HttpHeaders.contentTypeHeader:
              'application/x-www-form-urlencoded; charset=utf-8',
          HttpHeaders.acceptHeader: 'application/json',
        },
        body: encodedBody,
      ),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UnauthorizedException(
        message:
            '$providerName OAuth token exchange failed (${response.statusCode}).',
        code: 'OAUTH_EXCHANGE_FAILED',
      );
    }

    final decoded = _decodeJsonMap(
      response.body,
      errorMessage: 'Malformed JSON from $providerName token endpoint.',
    );
    return decoded;
  }

  Future<Map<String, dynamic>?> _findTrustedJwk({
    required String? kid,
    required String alg,
  }) async {
    var keys = await _getJwks(forceRefresh: false);
    var match = _matchJwk(keys, kid: kid, alg: alg);
    if (match != null) {
      return match;
    }

    // Refresh once on key miss to handle provider key rotation.
    keys = await _getJwks(forceRefresh: true);
    match = _matchJwk(keys, kid: kid, alg: alg);
    return match;
  }

  Future<List<Map<String, dynamic>>> _getJwks({
    required bool forceRefresh,
  }) async {
    final now = (clock?.call() ?? DateTime.now()).toUtc();
    final fetchedAt = _jwksFetchedAt;
    if (!forceRefresh &&
        _cachedJwks != null &&
        fetchedAt != null &&
        now.difference(fetchedAt) < jwksCacheTtl) {
      return _cachedJwks!;
    }

    final response = await _httpExecutor(
      OAuthHttpRequest(
        method: 'GET',
        uri: jwksUri,
        headers: const <String, String>{
          HttpHeaders.acceptHeader: 'application/json',
        },
      ),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UnauthorizedException(
        message: 'Failed to fetch $providerName JWKS keys.',
        code: 'OAUTH_JWKS_ERROR',
      );
    }

    final parsed = _decodeJsonMap(
      response.body,
      errorMessage: 'Invalid JWKS JSON from $providerName.',
    );
    final rawKeys = parsed['keys'];
    if (rawKeys is! List<dynamic>) {
      throw UnauthorizedException(
        message: 'Missing "keys" array in $providerName JWKS response.',
        code: 'OAUTH_JWKS_ERROR',
      );
    }

    final keys = rawKeys.whereType<Map<String, dynamic>>().toList();
    _cachedJwks = keys;
    _jwksFetchedAt = now;
    return keys;
  }

  static Map<String, dynamic>? _matchJwk(
    List<Map<String, dynamic>> keys, {
    required String? kid,
    required String alg,
  }) {
    final expectedKty = alg == JwtAlgorithm.rs256.value ? 'RSA' : 'EC';
    for (final key in keys) {
      if (key['kty'] != expectedKty) {
        continue;
      }
      if (kid != null) {
        if (key['kid'] == kid) {
          return key;
        }
      } else {
        return key;
      }
    }
    return null;
  }

  static bool _verifyWithJwk({
    required String alg,
    required Map<String, dynamic> jwk,
    required List<int> signingInput,
    required List<int> signature,
  }) {
    try {
      if (alg == JwtAlgorithm.rs256.value) {
        final rsaKey = RsaPublicKey.fromJwk(jwk);
        return JwtService.verifyAsymmetricSignature(
          algorithm: alg,
          signingInputBytes: signingInput,
          signatureBytes: signature,
          rsaPublicKey: rsaKey,
        );
      }
      if (alg == JwtAlgorithm.es256.value) {
        final ecKey = EcPublicKey.fromJwk(jwk);
        return JwtService.verifyAsymmetricSignature(
          algorithm: alg,
          signingInputBytes: signingInput,
          signatureBytes: signature,
          ecPublicKey: ecKey,
        );
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic> _decodeJsonMap(
    String raw, {
    required String errorMessage,
  }) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw UnauthorizedException(
          message: errorMessage,
          code: 'OAUTH_PROTOCOL_ERROR',
        );
      }
      return decoded;
    } on FormatException {
      throw UnauthorizedException(
        message: errorMessage,
        code: 'OAUTH_PROTOCOL_ERROR',
      );
    }
  }

  static Future<OAuthHttpResponse> _defaultHttpExecutor(
    OAuthHttpRequest request,
  ) async {
    final client = HttpClient();
    try {
      final ioRequest = await client.openUrl(request.method, request.uri);
      request.headers.forEach(ioRequest.headers.set);
      if (request.body != null) {
        ioRequest.write(request.body);
      }
      final ioResponse = await ioRequest.close();
      final body = await utf8.decodeStream(ioResponse);
      final responseHeaders = <String, String>{};
      ioResponse.headers.forEach((String name, List<String> values) {
        if (values.isNotEmpty) {
          responseHeaders[name.toLowerCase()] = values.join(', ');
        }
      });
      return OAuthHttpResponse(
        statusCode: ioResponse.statusCode,
        body: body,
        headers: responseHeaders,
      );
    } finally {
      client.close(force: true);
    }
  }
}

/// Google OAuth 2.0 / OIDC provider helper.
class GoogleOAuthProvider extends OAuthProvider {
  /// Creates a [GoogleOAuthProvider].
  GoogleOAuthProvider({
    required super.clientId,
    required this.clientSecret,
    required super.redirectUri,
    super.httpExecutor,
    super.idTokenVerifier,
    super.jwksCacheTtl,
    super.clock,
  }) : super(
          tokenEndpoint: Uri.parse('https://oauth2.googleapis.com/token'),
          jwksUri: Uri.parse('https://www.googleapis.com/oauth2/v3/certs'),
          trustedIssuers: const <String>{
            'https://accounts.google.com',
            'accounts.google.com',
          },
        );

  static final Uri _authEndpoint =
      Uri.parse('https://accounts.google.com/o/oauth2/v2/auth');

  /// Google OAuth client secret.
  final String clientSecret;

  @override
  String get providerName => 'google';

  @override
  Uri buildAuthorizationUrl({
    required String state,
    String? nonce,
    List<String>? scopes,
  }) {
    final effectiveScopes =
        scopes ?? const <String>['openid', 'email', 'profile'];
    return _authEndpoint.replace(
      queryParameters: <String, String>{
        'client_id': clientId,
        'redirect_uri': redirectUri.toString(),
        'response_type': 'code',
        'scope': effectiveScopes.join(' '),
        'state': state,
        'access_type': 'offline',
        if (nonce != null) 'nonce': nonce,
      },
    );
  }

  @override
  Future<OAuthUserProfile> exchangeCode(String code) async {
    final tokenResponse = await postTokenRequest(<String, String>{
      'code': code,
      'client_id': clientId,
      'client_secret': clientSecret,
      'redirect_uri': redirectUri.toString(),
      'grant_type': 'authorization_code',
    });

    final idToken = tokenResponse['id_token'];
    if (idToken is! String || idToken.isEmpty) {
      throw UnauthorizedException(
        message: 'Google token response is missing "id_token".',
        code: 'OAUTH_MISSING_ID_TOKEN',
      );
    }
    return verifyIdToken(idToken);
  }
}

/// Sign in with Apple OAuth 2.0 / OIDC provider helper.
class AppleOAuthProvider extends OAuthProvider {
  /// Creates an [AppleOAuthProvider].
  ///
  /// Provide either [privateKeyPem] / [ecPrivateKey] (along with [teamId] and
  /// [keyId]) so Zest automatically mints Apple's `ES256` `client_secret` JWT,
  /// or provide a pre-computed [clientSecret].
  AppleOAuthProvider({
    required super.clientId,
    required super.redirectUri,
    this.teamId,
    this.keyId,
    this.privateKeyPem,
    this.ecPrivateKey,
    this.clientSecret,
    super.httpExecutor,
    super.idTokenVerifier,
    super.jwksCacheTtl,
    super.clock,
  }) : super(
          tokenEndpoint: Uri.parse('https://appleid.apple.com/auth/token'),
          jwksUri: Uri.parse('https://appleid.apple.com/auth/keys'),
          trustedIssuers: const <String>{'https://appleid.apple.com'},
        );

  static final Uri _authEndpoint =
      Uri.parse('https://appleid.apple.com/auth/authorize');

  /// Apple Developer Team ID (`iss` in generated client secret JWT).
  final String? teamId;

  /// Apple Key ID (`kid` header in generated client secret JWT).
  final String? keyId;

  /// PEM-encoded `.p8` ECDSA P-256 private key for client secret generation.
  final String? privateKeyPem;

  /// Parsed [EcPrivateKey] alternative to [privateKeyPem].
  final EcPrivateKey? ecPrivateKey;

  /// Optional pre-signed Apple client secret string.
  final String? clientSecret;

  @override
  String get providerName => 'apple';

  @override
  Uri buildAuthorizationUrl({
    required String state,
    String? nonce,
    List<String>? scopes,
  }) {
    final effectiveScopes = scopes ?? const <String>['name', 'email'];
    return _authEndpoint.replace(
      queryParameters: <String, String>{
        'client_id': clientId,
        'redirect_uri': redirectUri.toString(),
        'response_type': 'code',
        if (effectiveScopes.isNotEmpty) 'response_mode': 'form_post',
        if (effectiveScopes.isNotEmpty) 'scope': effectiveScopes.join(' '),
        'state': state,
        if (nonce != null) 'nonce': nonce,
      },
    );
  }

  @override
  Future<OAuthUserProfile> exchangeCode(String code) async {
    final secret = _resolveClientSecret();
    final tokenResponse = await postTokenRequest(<String, String>{
      'code': code,
      'client_id': clientId,
      'client_secret': secret,
      'redirect_uri': redirectUri.toString(),
      'grant_type': 'authorization_code',
    });

    final idToken = tokenResponse['id_token'];
    if (idToken is! String || idToken.isEmpty) {
      throw UnauthorizedException(
        message: 'Apple token response is missing "id_token".',
        code: 'OAUTH_MISSING_ID_TOKEN',
      );
    }
    return verifyIdToken(idToken);
  }

  String _resolveClientSecret() {
    if (clientSecret != null && clientSecret!.isNotEmpty) {
      return clientSecret!;
    }
    if (teamId == null ||
        keyId == null ||
        (privateKeyPem == null && ecPrivateKey == null)) {
      throw StateError(
        'AppleOAuthProvider requires either clientSecret or '
        '(teamId, keyId, privateKeyPem/ecPrivateKey) to exchange codes.',
      );
    }

    final jwt = JwtService(
      JwtConfig.es256(
        privateKeyPem: privateKeyPem,
        ecPrivateKey: ecPrivateKey,
        keyId: keyId,
        issuer: teamId,
        audience: 'https://appleid.apple.com',
        clock: clock,
      ),
    );
    return jwt.signToken(
      subject: clientId,
      expiresIn: const Duration(minutes: 5),
    );
  }
}
