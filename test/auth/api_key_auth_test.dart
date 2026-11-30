import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('API Key Authentication & apiKeyMiddleware', () {
    test(
        'authenticates valid keys via x-api-key and Authorization ApiKey scheme and integrates RBAC + ZestContext',
        () async {
      var now = DateTime.utc(2026, 11, 30, 14);
      final store = InMemoryApiKeyStore();

      final serviceKey = store.issueKey(
        principalId: 'svc-billing',
        prefixTag: 'zest_live',
        roles: const <String>['service'],
        permissions: const <String>['invoices:write'],
        expiresAt: now.add(const Duration(hours: 1)),
      );
      final readOnlyKey = store.issueKey(
        principalId: 'svc-reader',
        roles: const <String>['viewer'],
        permissions: const <String>['invoices:read'],
      );

      // Keys must be stored hashed, never in plaintext.
      final authenticated = await store.authenticate(serviceKey);
      expect(authenticated, isNotNull);
      expect(authenticated!.keyHash, isNot(serviceKey));
      expect(authenticated.keyHash, SecurityUtils.sha256StringHex(serviceKey));

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.get(
        '/billing/invoices',
        middlewares: <ZestMiddleware>[
          apiKeyMiddleware(store: store, clock: () => now),
          requireRoles(const <String>['service', 'viewer']),
        ],
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'principal': req.requirePrincipal().id,
          'contextUserId': ZestContext.userId,
          'tokenType': req.requirePrincipal().claims.tokenType,
        }),
      );

      app.post(
        '/billing/invoices',
        middlewares: <ZestMiddleware>[
          apiKeyMiddleware(store: store, clock: () => now),
          requirePermissions(const <String>['invoices:write']),
        ],
        (ZestRequest req) => ZestResponse.json(
          <String, dynamic>{'createdBy': req.requirePrincipal().id},
          statusCode: 201,
        ),
      );

      // 1. x-api-key header succeeds.
      final res1 = await app.request(
        path: '/billing/invoices',
        headers: <String, String>{'x-api-key': serviceKey},
      );
      res1.expectStatus(200);
      expect(res1.jsonMap(), <String, dynamic>{
        'principal': 'svc-billing',
        'contextUserId': 'svc-billing',
        'tokenType': 'api_key',
      });

      // 2. Authorization: ApiKey <key> header succeeds.
      final res2 = await app.request(
        method: 'POST',
        path: '/billing/invoices',
        headers: <String, String>{'authorization': 'ApiKey $serviceKey'},
      );
      res2.expectStatus(201);
      expect(res2.jsonMap()['createdBy'], 'svc-billing');

      // 3. Insufficient permissions hits 403 Forbidden.
      final forbiddenRes = await app.request(
        method: 'POST',
        path: '/billing/invoices',
        headers: <String, String>{'x-api-key': readOnlyKey},
      );
      forbiddenRes.expectStatus(403);

      // 4. Missing or wrong key returns 401.
      final missingRes = await app.request(path: '/billing/invoices');
      missingRes.expectStatus(401);
      expect(missingRes.jsonMap()['code'], 'MISSING_API_KEY');

      final invalidRes = await app.request(
        path: '/billing/invoices',
        headers: <String, String>{'x-api-key': 'zest_live_wrong.badsecret'},
      );
      invalidRes.expectStatus(401);
      expect(invalidRes.jsonMap()['code'], 'INVALID_API_KEY');

      // 5. Revoked key returns 401 API_KEY_REVOKED.
      expect(store.revokeById(authenticated.id), isTrue);
      final revokedRes = await app.request(
        path: '/billing/invoices',
        headers: <String, String>{'x-api-key': serviceKey},
      );
      revokedRes.expectStatus(401);
      expect(revokedRes.jsonMap()['code'], 'API_KEY_REVOKED');

      // 6. Expired key returns 401 API_KEY_EXPIRED.
      final expiringKey = store.issueKey(
        principalId: 'svc-temp',
        expiresAt: now.add(const Duration(minutes: 5)),
      );
      now = now.add(const Duration(minutes: 10));
      final expiredRes = await app.request(
        path: '/billing/invoices',
        headers: <String, String>{'x-api-key': expiringKey},
      );
      expiredRes.expectStatus(401);
      expect(expiredRes.jsonMap()['code'], 'API_KEY_EXPIRED');
    });
  });
}
