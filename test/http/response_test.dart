import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('ZestResponse builders and header helpers', () {
    test('builds JSON and rawJson responses with UTF-8 content type', () {
      final jsonResp = ZestResponse.json(
        <String, dynamic>{'ok': true, 'count': 3},
        statusCode: 201,
        headers: const <String, String>{'X-Request-Id': 'req-1'},
      );

      expect(jsonResp.statusCode, equals(201));
      expect(
        jsonResp.contentType,
        equals('application/json; charset=utf-8'),
      );
      expect(jsonResp.header('x-request-id'), equals('req-1'));
      expect(
        jsonDecode(utf8.decode(jsonResp.bodyBytes!)),
        equals(<String, dynamic>{'ok': true, 'count': 3}),
      );

      final raw = ZestResponse.rawJson('{"cached":true}');
      expect(raw.statusCode, equals(200));
      expect(utf8.decode(raw.bodyBytes!), equals('{"cached":true}'));
    });

    test('builds text, bytes, empty, and stream responses', () async {
      final textResp = ZestResponse.text('hello zest');
      expect(textResp.statusCode, equals(200));
      expect(textResp.contentType, equals('text/plain; charset=utf-8'));
      expect(utf8.decode(textResp.bodyBytes!), equals('hello zest'));

      final bytes = Uint8List.fromList(<int>[1, 2, 3, 4]);
      final bytesResp = ZestResponse.bytes(
        bytes,
        contentType: 'image/png',
        statusCode: 202,
      );
      expect(bytesResp.statusCode, equals(202));
      expect(bytesResp.contentType, equals('image/png'));
      expect(bytesResp.bodyBytes, equals(bytes));

      final emptyResp = ZestResponse.empty();
      expect(emptyResp.statusCode, equals(HttpStatus.noContent));
      expect(emptyResp.bodyBytes, isNull);
      expect(emptyResp.isStream, isFalse);

      final streamResp = ZestResponse.stream(
        Stream<List<int>>.value(utf8.encode('chunk')),
        contentType: 'text/event-stream',
      );
      expect(streamResp.isStream, isTrue);
      expect(streamResp.contentType, equals('text/event-stream'));
    });

    test('supports fluent status, setHeader, and addHeader', () {
      final resp = ZestResponse.text('updated')
          .status(202)
          .setHeader('X-Trace', 'abc')
          .addHeader('Set-Cookie', 'a=1')
          .addHeader('Set-Cookie', 'b=2')
          .setHeader('Content-Type', 'text/markdown; charset=utf-8');

      expect(resp.statusCode, equals(202));
      expect(resp.header('x-trace'), equals('abc'));
      expect(resp.headers['set-cookie'], equals(<String>['a=1', 'b=2']));
      expect(resp.contentType, equals('text/markdown; charset=utf-8'));

      expect(() => resp.status(99), throwsRangeError);
    });
  });
}
