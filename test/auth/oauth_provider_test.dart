import 'dart:convert';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

String _encodeB64UrlUint(BigInt value, int byteLength) {
  final bytes = List<int>.filled(byteLength, 0);
  var v = value;
  for (var i = byteLength - 1; i >= 0; i--) {
    bytes[i] = (v & BigInt.from(0xFF)).toInt();
    v >>= 8;
  }
  return base64UrlEncode(bytes).replaceAll('=', '');
}

void main() {
  group('GoogleOAuthProvider and AppleOAuthProvider', () {
    test(
        'GoogleOAuthProvider builds auth URL and verifies mocked exchange + JWKS',
        () async {
      final now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final ecPrivate = EcPrivateKey(
        d: BigInt.parse(
          'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
          radix: 16,
        ),
      );
      final jwksPayload = jsonEncode(<String, dynamic>{
        'keys': <Map<String, dynamic>>[
          <String, dynamic>{
            'kty': 'EC',
            'crv': 'P-256',
            'kid': 'google-key-1',
            'x': _encodeB64UrlUint(ecPrivate.publicKey.x, 32),
            'y': _encodeB64UrlUint(ecPrivate.publicKey.y, 32),
          },
        ],
      });

      final idTokenIssuer = JwtService(
        JwtConfig.es256(
          ecPrivateKey: ecPrivate,
          keyId: 'google-key-1',
          issuer: 'https://accounts.google.com',
          audience: 'google-client-id',
          clock: () => now,
        ),
      );

      final validIdToken = idTokenIssuer.signToken(
        subject: 'goog_999',
        claims: const <String, dynamic>{
          'email': 'monir@gmail.com',
          'email_verified': true,
          'name': 'Monir',
          'picture': 'https://example.com/a.png',
          'nonce': 'nonce-123',
        },
      );

      final google = GoogleOAuthProvider(
        clientId: 'google-client-id',
        clientSecret: 'google-secret',
        redirectUri: Uri.parse('https://api.zest.dev/auth/google/callback'),
        clock: () => now,
        httpExecutor: (OAuthHttpRequest req) async {
          if (req.uri.toString() == 'https://oauth2.googleapis.com/token') {
            expect(req.method, equals('POST'));
            expect(req.body, contains('code=auth-code-1'));
            expect(req.body, contains('client_secret=google-secret'));
            return OAuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, dynamic>{'id_token': validIdToken}),
            );
          }
          if (req.uri.toString() ==
              'https://www.googleapis.com/oauth2/v3/certs') {
            return OAuthHttpResponse(statusCode: 200, body: jwksPayload);
          }
          return const OAuthHttpResponse(statusCode: 404, body: '{}');
        },
      );

      final authUrl = google.buildAuthorizationUrl(
        state: 'state-xyz',
        nonce: 'nonce-123',
      );
      expect(authUrl.host, equals('accounts.google.com'));
      expect(authUrl.queryParameters['client_id'], equals('google-client-id'));
      expect(authUrl.queryParameters['state'], equals('state-xyz'));
      expect(authUrl.queryParameters['nonce'], equals('nonce-123'));

      final profile = await google.exchangeCode('auth-code-1');
      expect(profile.provider, equals('google'));
      expect(profile.providerUserId, equals('goog_999'));
      expect(profile.email, equals('monir@gmail.com'));
      expect(profile.emailVerified, isTrue);
      expect(profile.name, equals('Monir'));
      expect(profile.pictureUrl, equals('https://example.com/a.png'));

      final verifiedDirect = await google.verifyIdToken(
        validIdToken,
        expectedNonce: 'nonce-123',
      );
      expect(verifiedDirect.providerUserId, equals('goog_999'));

      await expectLater(
        google.verifyIdToken(validIdToken, expectedNonce: 'wrong-nonce'),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.code, 'code', 'INVALID_ID_TOKEN_NONCE'),
        ),
      );
    });

    test(
        'AppleOAuthProvider builds auth URL, mints ES256 client_secret, and verifies ID token',
        () async {
      final now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final appleProviderKey = EcPrivateKey(
        d: BigInt.parse(
          'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
          radix: 16,
        ),
      );
      final clientSigningKey = EcPrivateKey(
        d: BigInt.parse(
          '519b423d715f8b581f4fa8ee59f4771a5b44c8130b4e3eacca54a56dda72b464',
          radix: 16,
        ),
      );

      final appleJwks = jsonEncode(<String, dynamic>{
        'keys': <Map<String, dynamic>>[
          <String, dynamic>{
            'kty': 'EC',
            'crv': 'P-256',
            'kid': 'apple-kid-1',
            'x': _encodeB64UrlUint(appleProviderKey.publicKey.x, 32),
            'y': _encodeB64UrlUint(appleProviderKey.publicKey.y, 32),
          },
        ],
      });

      final appleIdToken = JwtService(
        JwtConfig.es256(
          ecPrivateKey: appleProviderKey,
          keyId: 'apple-kid-1',
          issuer: 'https://appleid.apple.com',
          audience: 'com.zest.app',
          clock: () => now,
        ),
      ).signToken(
        subject: 'apple_user_77',
        claims: const <String, dynamic>{
          'email': 'priv@privaterelay.appleid.com',
          'email_verified': 'true',
        },
      );

      String? capturedClientSecret;

      final apple = AppleOAuthProvider(
        clientId: 'com.zest.app',
        redirectUri: Uri.parse('https://api.zest.dev/auth/apple/callback'),
        teamId: 'TEAM123456',
        keyId: 'KEY987654',
        ecPrivateKey: clientSigningKey,
        clock: () => now,
        httpExecutor: (OAuthHttpRequest req) async {
          if (req.uri.toString() == 'https://appleid.apple.com/auth/token') {
            final params = Uri.splitQueryString(req.body!);
            capturedClientSecret = params['client_secret'];
            return OAuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, dynamic>{'id_token': appleIdToken}),
            );
          }
          if (req.uri.toString() == 'https://appleid.apple.com/auth/keys') {
            return OAuthHttpResponse(statusCode: 200, body: appleJwks);
          }
          return const OAuthHttpResponse(statusCode: 404, body: '{}');
        },
      );

      final authUrl = apple.buildAuthorizationUrl(
        state: 'apple-state',
        nonce: 'apple-nonce',
      );
      expect(authUrl.host, equals('appleid.apple.com'));
      expect(authUrl.queryParameters['response_mode'], equals('form_post'));
      expect(authUrl.queryParameters['state'], equals('apple-state'));

      final profile = await apple.exchangeCode('apple-code-1');
      expect(profile.provider, equals('apple'));
      expect(profile.providerUserId, equals('apple_user_77'));
      expect(profile.email, equals('priv@privaterelay.appleid.com'));
      expect(profile.emailVerified, isTrue);

      // Verify Apple client_secret JWT minted by AppleOAuthProvider is valid ES256.
      expect(capturedClientSecret, isNotNull);
      final clientSecretVerifier = JwtService(
        JwtConfig.es256(
          ecPublicKey: clientSigningKey.publicKey,
          issuer: 'TEAM123456',
          audience: 'https://appleid.apple.com',
          clock: () => now,
        ),
      );
      expect(
        clientSecretVerifier.verifyToken(capturedClientSecret!).subject,
        equals('com.zest.app'),
      );
    });
  });
}
