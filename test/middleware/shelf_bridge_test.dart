import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('fromShelfMiddleware adapter', () {
    test('bridges headers, body, context, and response modifications',
        () async {
      final shelfStyle = fromShelfMiddleware((ShelfHandler innerHandler) {
        return (ShelfBridgeRequest request) async {
          if (request.headers['x-block'] == 'true') {
            return ShelfBridgeResponse.forbidden('Blocked by shelf');
          }

          final updated = request.change(
            context: <String, Object?>{'shelfUser': 'bob'},
          );
          final response = await innerHandler(updated);
          return response.change(
            headers: <String, Object?>{'X-Adapted-By': 'shelf-bridge'},
          );
        };
      });

      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..use(shelfStyle)
        ..post('/greet', (ZestRequest req) async {
          final body = await req.readAsString();
          return ZestResponse.json(<String, dynamic>{
            'user': req.requireValue<String>('shelfUser'),
            'requestId': req.requestId,
            'body': body,
          });
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final okReq = await client.post('127.0.0.1', app.port!, '/greet');
      okReq.headers.set('X-Request-Id', 'shelf-req-1');
      okReq.write('hello');
      final okRes = await okReq.close();
      final okBody =
          jsonDecode(await utf8.decodeStream(okRes)) as Map<String, dynamic>;

      expect(okRes.statusCode, equals(200));
      expect(okRes.headers.value('x-adapted-by'), equals('shelf-bridge'));
      expect(okBody['user'], equals('bob'));
      expect(okBody['requestId'], equals('shelf-req-1'));
      expect(okBody['body'], equals('hello'));

      final blockedReq = await client.post('127.0.0.1', app.port!, '/greet');
      blockedReq.headers.set('X-Block', 'true');
      final blockedRes = await blockedReq.close();
      final blockedBody = await utf8.decodeStream(blockedRes);

      expect(blockedRes.statusCode, equals(403));
      expect(blockedBody, equals('Blocked by shelf'));
    });
  });
}
