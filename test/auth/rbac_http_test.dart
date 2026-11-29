import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

Future<({int statusCode, Map<String, dynamic> json})> _request(
  HttpClient client,
  String method,
  int port,
  String path, {
  String? bearerToken,
}) async {
  final req = await client.openUrl(
    method,
    Uri.parse('http://127.0.0.1:$port$path'),
  );
  if (bearerToken != null) {
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
  }
  final res = await req.close();
  final body = await utf8.decodeStream(res);
  return (
    statusCode: res.statusCode,
    json: jsonDecode(body) as Map<String, dynamic>,
  );
}

void main() {
  group('authMiddleware and RBAC guards over HTTP', () {
    test('enforces 401 unauthenticated, 403 roles/permissions/policy, and 200',
        () async {
      final jwt = JwtService(
        JwtConfig.hs256(
          secret: 'zest-rbac-integration-secret',
          issuer: 'zest-auth',
        ),
      );

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(recoverMiddleware())
        ..get(
          '/public',
          (ZestRequest req) => ZestResponse.json(<String, dynamic>{
            'authenticated': req.principal != null,
            'userId': req.principal?.id,
          }),
          middlewares: <ZestMiddleware>[
            authMiddleware(jwtService: jwt, optional: true),
          ],
        )
        ..group('/api', (ZestRouteGroup api) {
          api
            ..use(authMiddleware(jwtService: jwt))
            ..get('/profile', (ZestRequest req) {
              final principal = req.requirePrincipal();
              return ZestResponse.json(<String, dynamic>{
                'id': principal.id,
                'roles': principal.roles.toList(),
              });
            })
            ..get(
              '/admin',
              (ZestRequest req) => ZestResponse.json({'ok': true}),
              middlewares: <ZestMiddleware>[
                requireRoles(const <String>['admin']),
              ],
            )
            ..post(
              '/orders/refund',
              (ZestRequest req) => ZestResponse.json({'refunded': true}),
              middlewares: <ZestMiddleware>[
                requirePermissions(
                  const <String>['orders:read', 'orders:refund'],
                ),
              ],
            )
            ..get(
              '/users/:id/settings',
              (ZestRequest req) => ZestResponse.json(<String, dynamic>{
                'ownerId': req.param('id'),
                'actorId': req.requirePrincipal().id,
              }),
              middlewares: <ZestMiddleware>[
                requirePolicy(
                  (ZestRequest req, AuthPrincipal principal) =>
                      principal.hasRole('admin') ||
                      principal.id == req.param('id'),
                  message: 'Cannot access another user settings.',
                ),
              ],
            );
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final userToken = jwt.signToken(
        subject: 'usr_1',
        roles: const <String>['member'],
        permissions: const <String>['orders:read'],
      );
      final refundToken = jwt.signToken(
        subject: 'usr_2',
        roles: const <String>['support'],
        permissions: const <String>['orders:read', 'orders:refund'],
      );
      final adminToken = jwt.signToken(
        subject: 'admin_1',
        roles: const <String>['admin'],
      );

      // Optional auth without token -> 200 anonymous.
      final anonPublic = await _request(client, 'GET', app.port!, '/public');
      expect(anonPublic.statusCode, equals(200));
      expect(anonPublic.json['authenticated'], isFalse);

      // Optional auth with valid token -> 200 with principal.
      final authPublic = await _request(
        client,
        'GET',
        app.port!,
        '/public',
        bearerToken: userToken,
      );
      expect(authPublic.statusCode, equals(200));
      expect(authPublic.json['authenticated'], isTrue);
      expect(authPublic.json['userId'], equals('usr_1'));

      // Protected route without token -> 401.
      final missingAuth =
          await _request(client, 'GET', app.port!, '/api/profile');
      expect(missingAuth.statusCode, equals(401));
      expect(missingAuth.json['code'], equals('MISSING_AUTH_TOKEN'));

      // Protected route with valid token -> 200.
      final okProfile = await _request(
        client,
        'GET',
        app.port!,
        '/api/profile',
        bearerToken: userToken,
      );
      expect(okProfile.statusCode, equals(200));
      expect(okProfile.json['id'], equals('usr_1'));

      // Role guard: member -> 403, admin -> 200.
      final forbiddenAdmin = await _request(
        client,
        'GET',
        app.port!,
        '/api/admin',
        bearerToken: userToken,
      );
      expect(forbiddenAdmin.statusCode, equals(403));
      expect(forbiddenAdmin.json['code'], equals('INSUFFICIENT_ROLE'));

      final allowedAdmin = await _request(
        client,
        'GET',
        app.port!,
        '/api/admin',
        bearerToken: adminToken,
      );
      expect(allowedAdmin.statusCode, equals(200));

      // Permission guard: missing orders:refund -> 403, full perms -> 200.
      final forbiddenRefund = await _request(
        client,
        'POST',
        app.port!,
        '/api/orders/refund',
        bearerToken: userToken,
      );
      expect(forbiddenRefund.statusCode, equals(403));
      expect(
        forbiddenRefund.json['code'],
        equals('INSUFFICIENT_PERMISSIONS'),
      );

      final allowedRefund = await _request(
        client,
        'POST',
        app.port!,
        '/api/orders/refund',
        bearerToken: refundToken,
      );
      expect(allowedRefund.statusCode, equals(200));

      // Custom ownership policy: usr_1 accessing usr_2 -> 403; usr_1 -> 200; admin -> 200.
      final otherUserDenied = await _request(
        client,
        'GET',
        app.port!,
        '/api/users/usr_2/settings',
        bearerToken: userToken,
      );
      expect(otherUserDenied.statusCode, equals(403));
      expect(otherUserDenied.json['code'], equals('POLICY_DENIED'));

      final ownAllowed = await _request(
        client,
        'GET',
        app.port!,
        '/api/users/usr_1/settings',
        bearerToken: userToken,
      );
      expect(ownAllowed.statusCode, equals(200));
      expect(ownAllowed.json['ownerId'], equals('usr_1'));

      final adminOverride = await _request(
        client,
        'GET',
        app.port!,
        '/api/users/usr_2/settings',
        bearerToken: adminToken,
      );
      expect(adminOverride.statusCode, equals(200));
      expect(adminOverride.json['actorId'], equals('admin_1'));
    });
  });
}
