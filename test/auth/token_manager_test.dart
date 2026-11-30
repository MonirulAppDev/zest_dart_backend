import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('RefreshTokenService & TokenRevocationStore', () {
    test(
        'rotates refresh tokens safely and revokes entire family on reuse replay',
        () async {
      final now = DateTime.utc(2026, 11, 30, 12);
      final jwt = JwtService(
        JwtConfig.hs256(
          secret: 'refresh-rotation-test-secret-32-chars!!',
          clock: () => now,
        ),
      );
      final revocationStore = InMemoryTokenRevocationStore(clock: () => now);
      final manager = RefreshTokenService(
        jwtService: jwt,
        revocationStore: revocationStore,
        accessTtl: const Duration(minutes: 10),
        refreshTtl: const Duration(days: 7),
      );

      final pair1 = await manager.issueTokenPair(
        subject: 'user-42',
        roles: const <String>['member'],
        permissions: const <String>['orders:read'],
        claims: const <String, dynamic>{'org': 'acme'},
      );
      expect(pair1.familyId, isNotEmpty);
      expect(pair1.accessJti, isNot(pair1.refreshJti));

      // Rotate #1 -> produces pair #2 in the same family, revoking pair1.refreshJti.
      final pair2 = await manager.rotateRefreshToken(pair1.refreshToken);
      expect(pair2.familyId, pair1.familyId);
      expect(pair2.refreshJti, isNot(pair1.refreshJti));
      expect(await manager.isRevoked(pair1.refreshJti), isTrue);

      final rotatedClaims = await manager.verifyAccessToken(pair2.accessToken);
      expect(rotatedClaims.subject, 'user-42');
      expect(rotatedClaims.roles, <String>['member']);
      expect(rotatedClaims.permissions, <String>['orders:read']);
      expect(rotatedClaims.extra['org'], 'acme');

      // Replaying already-consumed pair1.refreshToken triggers family-wide revocation!
      await expectLater(
        manager.rotateRefreshToken(pair1.refreshToken),
        throwsA(
          isA<RevokedTokenException>().having(
            (RevokedTokenException e) => e.code,
            'code',
            'TOKEN_REUSE_DETECTED',
          ),
        ),
      );

      expect(await revocationStore.isFamilyRevoked(pair1.familyId), isTrue);

      // Even the legitimate latest pair2 refresh & access tokens are now rejected!
      await expectLater(
        manager.rotateRefreshToken(pair2.refreshToken),
        throwsA(isA<RevokedTokenException>()),
      );
      await expectLater(
        manager.verifyAccessToken(pair2.accessToken),
        throwsA(isA<RevokedTokenException>()),
      );
    });

    test(
        'revoked jti blocks access tokens both directly and in authMiddleware HTTP routes',
        () async {
      final revocationStore = InMemoryTokenRevocationStore();
      final jwt = JwtService(
        const JwtConfig.hs256(
          secret: 'token-revocation-http-secret-32-chars!',
        ),
      );
      final manager = RefreshTokenService(
        jwtService: jwt,
        revocationStore: revocationStore,
      );

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.get(
        '/me',
        middlewares: <ZestMiddleware>[
          authMiddleware(jwtService: jwt, revocationStore: revocationStore),
        ],
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'userId': req.requirePrincipal().id,
        }),
      );

      final pair = await manager.issueTokenPair(subject: 'alice');

      final okRes = await app.request(
        path: '/me',
        headers: <String, String>{
          'authorization': 'Bearer ${pair.accessToken}'
        },
      );
      okRes.expectStatus(200);
      expect(okRes.jsonMap()['userId'], 'alice');

      // Simulate logout by revoking the access token directly.
      await manager.revokeJwt(pair.accessToken);
      expect(await manager.isRevoked(pair.accessJti), isTrue);

      final rejectedRes = await app.request(
        path: '/me',
        headers: <String, String>{
          'authorization': 'Bearer ${pair.accessToken}'
        },
      );
      rejectedRes.expectStatus(401);
      expect(rejectedRes.jsonMap()['code'], 'TOKEN_REVOKED');
    });

    test(
        'CacheTokenRevocationStore delegates jti and family revocations with TTL',
        () async {
      var now = DateTime.utc(2026, 11, 30, 8);
      final cache = MemoryCache(clock: () => now);
      addTearDown(cache.dispose);

      final store = CacheTokenRevocationStore(cache);
      await store.revokeToken('jti-1', ttl: const Duration(minutes: 5));
      await store.revokeFamily('fam-1', ttl: const Duration(minutes: 10));

      expect(await store.isTokenRevoked('jti-1'), isTrue);
      expect(await store.isFamilyRevoked('fam-1'), isTrue);

      now = now.add(const Duration(minutes: 6));
      expect(await store.isTokenRevoked('jti-1'), isFalse);
      expect(await store.isFamilyRevoked('fam-1'), isTrue);
    });
  });
}
