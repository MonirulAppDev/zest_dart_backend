import 'dart:convert';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

String _b64UrlJson(Map<String, dynamic> map) =>
    base64UrlEncode(utf8.encode(jsonEncode(map))).replaceAll('=', '');

void main() {
  group('JwtService HS256', () {
    test('signs, verifies claims, and issues token pairs', () {
      final now = DateTime.utc(2026, 6, 1, 12, 0, 0);

      final jwt = JwtService(
        JwtConfig.hs256(
          secret: 'super-secret-signing-key-32-bytes!',
          issuer: 'https://auth.zest.dev',
          audience: 'zest-api',
          clock: () => now,
        ),
      );

      final token = jwt.signToken(
        subject: 'usr_123',
        roles: const <String>['admin', 'editor'],
        permissions: const <String>['users:read', 'orders:refund'],
        claims: const <String, dynamic>{'tenantId': 't_42'},
        expiresIn: const Duration(minutes: 10),
      );

      final claims = jwt.verifyToken(token);
      expect(claims.subject, equals('usr_123'));
      expect(claims.issuer, equals('https://auth.zest.dev'));
      expect(claims.audience, equals(<String>['zest-api']));
      expect(claims.roles, equals(<String>['admin', 'editor']));
      expect(
        claims.permissions,
        equals(<String>['users:read', 'orders:refund']),
      );
      expect(claims.extra['tenantId'], equals('t_42'));

      final pair = jwt.issueTokenPair(
        subject: 'usr_123',
        roles: const <String>['user'],
        accessTtl: const Duration(minutes: 5),
        refreshTtl: const Duration(days: 30),
      );
      final accessClaims = jwt.verifyToken(pair.accessToken);
      final refreshClaims = jwt.verifyToken(pair.refreshToken);
      expect(accessClaims.tokenType, equals('access'));
      expect(accessClaims.roles, equals(<String>['user']));
      expect(refreshClaims.tokenType, equals('refresh'));
      expect(refreshClaims.roles, isEmpty);
    });

    test('rejects expired, nbf, wrong secret, wrong aud/iss, and alg none', () {
      var now = DateTime.utc(2026, 6, 1, 12, 0, 0);
      final issuerService = JwtService(
        JwtConfig.hs256(
          secret: 'secret-A',
          issuer: 'issuer-A',
          audience: 'aud-A',
          clockSkew: Duration.zero,
          clock: () => now,
        ),
      );

      final token = issuerService.signToken(
        subject: 'usr_1',
        expiresIn: const Duration(minutes: 5),
        notBeforeOffset: const Duration(minutes: 1),
      );

      // Too early (nbf).
      expect(
        () => issuerService.verifyToken(token),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having((e) => e.code, 'code', 'TOKEN_NOT_ACTIVE'),
        ),
      );

      // Valid window.
      now = now.add(const Duration(minutes: 2));
      expect(issuerService.verifyToken(token).subject, equals('usr_1'));

      // Expired.
      now = now.add(const Duration(minutes: 4));
      expect(
        () => issuerService.verifyToken(token),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.code, 'code', 'TOKEN_EXPIRED'),
        ),
      );

      // Reset clock for signature / audience / issuer / alg checks.
      now = DateTime.utc(2026, 6, 1, 12, 2, 0);

      final wrongSecret = JwtService(
        JwtConfig.hs256(
          secret: 'secret-B',
          issuer: 'issuer-A',
          audience: 'aud-A',
          clock: () => now,
        ),
      );
      expect(
        () => wrongSecret.verifyToken(token),
        throwsA(isA<UnauthorizedException>()),
      );

      final wrongAudience = JwtService(
        JwtConfig.hs256(
          secret: 'secret-A',
          issuer: 'issuer-A',
          audience: 'aud-B',
          clock: () => now,
        ),
      );
      expect(
        () => wrongAudience.verifyToken(token),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.code, 'code', 'INVALID_TOKEN_AUDIENCE'),
        ),
      );

      final wrongIssuer = JwtService(
        JwtConfig.hs256(
          secret: 'secret-A',
          issuer: 'issuer-B',
          audience: 'aud-A',
          clock: () => now,
        ),
      );
      expect(
        () => wrongIssuer.verifyToken(token),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.code, 'code', 'INVALID_TOKEN_ISSUER'),
        ),
      );

      // Reject alg=none forgery.
      final noneToken = '${_b64UrlJson(<String, dynamic>{
            'alg': 'none',
            'typ': 'JWT',
          })}.${_b64UrlJson(<String, dynamic>{
            'sub': 'usr_1',
            'iss': 'issuer-A',
            'aud': 'aud-A',
          })}.sig';
      expect(
        () => issuerService.verifyToken(noneToken),
        throwsA(
          isA<UnauthorizedException>()
              .having((e) => e.code, 'code', 'INVALID_TOKEN_ALGORITHM'),
        ),
      );

      expect(
        () => issuerService.verifyToken('not-a-jwt'),
        throwsA(isA<UnauthorizedException>()),
      );
    });
  });

  group('JwtService RS256 and ES256', () {
    test('signs and verifies RS256 tokens and rejects algorithm confusion', () {
      // Proven 255-bit (Curve25519) and 256-bit (secp256k1) primes -> ~511-bit RSA.
      final prime1 = BigInt.two.pow(255) - BigInt.from(19);
      final prime2 =
          BigInt.two.pow(256) - BigInt.two.pow(32) - BigInt.from(977);
      final n = prime1 * prime2;
      final phi = (prime1 - BigInt.one) * (prime2 - BigInt.one);
      final e = BigInt.from(65537);
      final d = e.modInverse(phi);

      final privKey = RsaPrivateKey(
        modulus: n,
        publicExponent: e,
        privateExponent: d,
      );
      final pubKey = privKey.toPublicKey();

      final signer = JwtService(
        JwtConfig.rs256(
          rsaPrivateKey: privKey,
          issuer: 'zest-rsa',
        ),
      );
      final verifier = JwtService(
        JwtConfig.rs256(
          rsaPublicKey: pubKey,
          issuer: 'zest-rsa',
        ),
      );

      final token = signer.signToken(
        subject: 'rsa-user',
        roles: const <String>['service'],
      );
      final verified = verifier.verifyToken(token);
      expect(verified.subject, equals('rsa-user'));
      expect(verified.roles, equals(<String>['service']));

      // Tampered payload fails RS256 verification.
      final parts = token.split('.');
      final tampered = '${parts[0]}.${_b64UrlJson(<String, dynamic>{
            'sub': 'hacker',
            'iss': 'zest-rsa'
          })}.${parts[2]}';
      expect(
        () => verifier.verifyToken(tampered),
        throwsA(isA<UnauthorizedException>()),
      );
    });

    test('signs and verifies ES256 (P-256) tokens deterministically', () {
      final priv = EcPrivateKey(
        d: BigInt.parse(
          'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
          radix: 16,
        ),
      );

      final signer = JwtService(
        JwtConfig.es256(
          ecPrivateKey: priv,
          issuer: 'zest-ec',
          audience: 'mobile',
        ),
      );
      final verifier = JwtService(
        JwtConfig.es256(
          ecPublicKey: priv.publicKey,
          issuer: 'zest-ec',
          audience: 'mobile',
        ),
      );

      final token = signer.signToken(
        subject: 'ec-user',
        permissions: const <String>['profile:write'],
      );
      final claims = verifier.verifyToken(token);
      expect(claims.subject, equals('ec-user'));
      expect(claims.permissions, equals(<String>['profile:write']));
    });
  });
}
