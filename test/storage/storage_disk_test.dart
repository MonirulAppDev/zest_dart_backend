import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('LocalStorageDisk', () {
    late Directory tempDir;
    late DateTime now;
    late LocalStorageDisk disk;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('zest_local_storage_');
      now = DateTime.utc(2026, 11, 30, 15, 0, 0);
      disk = LocalStorageDisk(
        tempDir.path,
        baseUrl: 'https://cdn.zest.dev/uploads',
        signingSecret: 'local-disk-hmac-secret',
        clock: () => now,
      );
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('supports put, get, exists, delete, and HMAC signed URL verification',
        () async {
      final bytes = Uint8List.fromList(utf8.encode('hello zest storage'));

      final meta = await disk.put(
        'tenants/acme/readme.txt',
        bytes,
        contentType: 'text/plain',
        metadata: const <String, String>{'owner': 'alice'},
      );
      expect(meta.path, 'tenants/acme/readme.txt');
      expect(meta.sizeBytes, bytes.length);
      expect(meta.contentType, 'text/plain');
      expect(meta.url, 'https://cdn.zest.dev/uploads/tenants/acme/readme.txt');

      expect(await disk.exists('tenants/acme/readme.txt'), isTrue);
      expect(await disk.get('tenants/acme/readme.txt'), bytes);
      expect(await disk.get('tenants/acme/missing.txt'), isNull);

      final urlStr = await disk.signedUrl(
        'tenants/acme/readme.txt',
        expiresIn: const Duration(minutes: 10),
      );
      final parsedUrl = Uri.parse(urlStr);
      expect(
        disk.verifySignedUrl(parsedUrl, path: 'tenants/acme/readme.txt'),
        isTrue,
      );
      expect(
        disk.verifySignedUrl(
          parsedUrl,
          path: 'tenants/acme/readme.txt',
          method: 'DELETE',
        ),
        isFalse,
      );

      // Expires cleanly once clock advances past expiresIn.
      now = now.add(const Duration(minutes: 11));
      expect(
        disk.verifySignedUrl(parsedUrl, path: 'tenants/acme/readme.txt'),
        isFalse,
      );

      await disk.delete('tenants/acme/readme.txt');
      expect(await disk.exists('tenants/acme/readme.txt'), isFalse);
      // Deleting missing key is a safe no-op.
      await disk.delete('tenants/acme/readme.txt');
    });

    test('rejects path traversal and absolute paths on all operations',
        () async {
      for (final malicious in <String>[
        '../outside.txt',
        'sub/../../escape.txt',
        r'..\escape.txt',
        '/etc/passwd',
        r'C:\Windows\win.ini',
        'bad\x00key.txt',
      ]) {
        await expectLater(
          disk.put(malicious, Uint8List.fromList(<int>[1, 2])),
          throwsA(isA<BadRequestException>()),
          reason: 'put should block "$malicious"',
        );
        await expectLater(
          disk.get(malicious),
          throwsA(isA<BadRequestException>()),
          reason: 'get should block "$malicious"',
        );
        await expectLater(
          disk.exists(malicious),
          throwsA(isA<BadRequestException>()),
          reason: 'exists should block "$malicious"',
        );
        await expectLater(
          disk.delete(malicious),
          throwsA(isA<BadRequestException>()),
          reason: 'delete should block "$malicious"',
        );
      }
    });
  });

  group('S3CompatibleStorageDisk', () {
    test(
        'executes put/get/exists/delete with AWS SigV4 headers and presigned URLs',
        () async {
      final bucketObjects =
          <String, ({Uint8List bytes, String? contentType})>{};
      final capturedRequests = <S3HttpRequest>[];
      final fixedClock = DateTime.utc(2026, 11, 30, 10, 30, 0);

      final s3 = S3CompatibleStorageDisk.parse(
        endpoint: 'https://account123.r2.cloudflarestorage.com',
        bucket: 'zest-media',
        region: 'auto',
        accessKey: 'AKIAZESTEXAMPLE',
        secretKey: 'super-secret-s3-signing-key',
        clock: () => fixedClock,
        httpExecutor: (S3HttpRequest req) async {
          capturedRequests.add(req);
          final key = req.uri.pathSegments.skip(1).join('/');
          switch (req.method) {
            case 'PUT':
              bucketObjects[key] = (
                bytes: req.bodyBytes ?? Uint8List(0),
                contentType: req.headers['content-type'],
              );
              return const S3HttpResponse(
                statusCode: 200,
                headers: <String, String>{'etag': '"abc123etag"'},
              );
            case 'GET':
              final obj = bucketObjects[key];
              if (obj == null) {
                return const S3HttpResponse(statusCode: 404);
              }
              return S3HttpResponse(statusCode: 200, bodyBytes: obj.bytes);
            case 'HEAD':
              return S3HttpResponse(
                statusCode: bucketObjects.containsKey(key) ? 200 : 404,
              );
            case 'DELETE':
              bucketObjects.remove(key);
              return const S3HttpResponse(statusCode: 204);
            default:
              return const S3HttpResponse(statusCode: 400);
          }
        },
      );

      final payload = Uint8List.fromList(<int>[10, 20, 30, 40]);
      final meta = await s3.put(
        'avatars/u-1.png',
        payload,
        contentType: 'image/png',
        metadata: const <String, String>{'tenant': 'acme'},
      );

      expect(meta.path, 'avatars/u-1.png');
      expect(meta.etag, 'abc123etag');
      expect(
        meta.url,
        'https://account123.r2.cloudflarestorage.com/zest-media/avatars/u-1.png',
      );

      final putReq = capturedRequests.first;
      expect(
        putReq.headers['authorization'],
        startsWith(
          'AWS4-HMAC-SHA256 Credential=AKIAZESTEXAMPLE/20261130/auto/s3/aws4_request, '
          'SignedHeaders=',
        ),
      );
      expect(putReq.headers['x-amz-date'], '20261130T103000Z');
      expect(putReq.headers['x-amz-meta-tenant'], 'acme');

      expect(await s3.exists('avatars/u-1.png'), isTrue);
      expect(await s3.get('avatars/u-1.png'), payload);
      expect(await s3.get('avatars/missing.png'), isNull);

      final presigned = Uri.parse(
        await s3.signedUrl(
          'avatars/u-1.png',
          expiresIn: const Duration(minutes: 5),
        ),
      );
      expect(presigned.queryParameters['X-Amz-Algorithm'], 'AWS4-HMAC-SHA256');
      expect(
        presigned.queryParameters['X-Amz-Credential'],
        'AKIAZESTEXAMPLE/20261130/auto/s3/aws4_request',
      );
      expect(presigned.queryParameters['X-Amz-Date'], '20261130T103000Z');
      expect(presigned.queryParameters['X-Amz-Expires'], '300');
      expect(presigned.queryParameters['X-Amz-SignedHeaders'], 'host');
      expect(
        presigned.queryParameters['X-Amz-Signature'],
        matches(RegExp(r'^[0-9a-f]{64}$')),
      );

      await s3.delete('avatars/u-1.png');
      expect(await s3.exists('avatars/u-1.png'), isFalse);
    });
  });
}
