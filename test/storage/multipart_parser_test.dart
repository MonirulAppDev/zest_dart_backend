import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

Uint8List _buildMultipartBody(
  String boundary,
  List<({String headers, List<int> content})> parts,
) {
  final builder = BytesBuilder(copy: false);
  for (final part in parts) {
    builder.add(utf8.encode('--$boundary\r\n'));
    builder.add(utf8.encode('${part.headers}\r\n\r\n'));
    builder.add(part.content);
    builder.add(utf8.encode('\r\n'));
  }
  builder.add(utf8.encode('--$boundary--\r\n'));
  return builder.takeBytes();
}

void main() {
  group('MultipartParser & req.readMultipart()', () {
    test(
        'parses text fields and arbitrary binary files accurately over Zest app.request()',
        () async {
      const boundary = '----ZestBoundary987654';
      final binaryPng = Uint8List.fromList(<int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG header w/ CRLF
        0x00, 0xFF, 0xFE, 0x0D, 0x0A, 0x2D, 0x2D, // null/high/CRLF bytes
      ]);

      final payload = _buildMultipartBody(
        boundary,
        <({String headers, List<int> content})>[
          (
            headers: 'Content-Disposition: form-data; name="title"',
            content: utf8.encode('Quarterly Report'),
          ),
          (
            headers: 'Content-Disposition: form-data; name="tag"',
            content: utf8.encode('finance'),
          ),
          (
            headers: 'Content-Disposition: form-data; name="tag"',
            content: utf8.encode('q4'),
          ),
          (
            headers:
                'Content-Disposition: form-data; name="avatar"; filename="../../unsafe/logo.png"\r\n'
                    'Content-Type: image/png; charset=binary',
            content: binaryPng,
          ),
          (
            headers:
                'Content-Disposition: form-data; name="empty"; filename="empty.txt"\r\n'
                    'Content-Type: text/plain',
            content: const <int>[],
          ),
        ],
      );

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.post('/upload', (ZestRequest req) async {
        final form = await req.readMultipart(
          const MultipartOptions(
            allowedMimeTypes: <String>{'image/*', 'text/plain'},
            allowedExtensions: <String>{'.png', 'txt'},
            maxFiles: 3,
          ),
        );
        final avatar = form.file('avatar')!;
        final empty = form.file('empty')!;

        return ZestResponse.json(<String, dynamic>{
          'title': form.fields['title'],
          'tags': form.fieldValues['tag'],
          'avatarName': avatar.fileName,
          'avatarMime': avatar.contentType,
          'avatarExt': avatar.extension,
          'avatarBytes': avatar.bytes,
          'emptySize': empty.sizeBytes,
        });
      });

      final res = await app.request(
        method: 'POST',
        path: '/upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data; boundary="$boundary"',
        },
        body: payload,
      );

      res.expectStatus(200);
      final json = res.jsonMap();
      expect(json['title'], 'Quarterly Report');
      expect(json['tags'], <String>['finance', 'q4']);
      expect(json['avatarName'], 'logo.png');
      expect(json['avatarMime'], 'image/png');
      expect(json['avatarExt'], '.png');
      expect(json['avatarBytes'], binaryPng);
      expect(json['emptySize'], 0);
    });

    test(
        'enforces size limits, MIME/extension whitelists, file count, and rejects malformed payloads',
        () async {
      const boundary = 'ZestTestBound';

      final exeBody = _buildMultipartBody(
        boundary,
        <({String headers, List<int> content})>[
          (
            headers:
                'Content-Disposition: form-data; name="doc"; filename="script.exe"\r\n'
                    'Content-Type: application/x-msdownload',
            content: Uint8List.fromList(List<int>.filled(64, 1)),
          ),
        ],
      );

      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.post('/strict-upload', (ZestRequest req) async {
        await req.readMultipart(
          const MultipartOptions(
            maxTotalBytes: 256,
            maxFileBytes: 32,
            maxFiles: 1,
            allowedMimeTypes: <String>{'image/png'},
            allowedExtensions: <String>{'.png'},
          ),
        );
        return ZestResponse.text('ok');
      });

      // Exceeds maxTotalBytes (256) or maxFileBytes (32).
      final hugeBody = _buildMultipartBody(
        boundary,
        <({String headers, List<int> content})>[
          (
            headers:
                'Content-Disposition: form-data; name="pic"; filename="big.png"\r\n'
                    'Content-Type: image/png',
            content: Uint8List(48),
          ),
        ],
      );
      final fileTooLarge = await app.request(
        method: 'POST',
        path: '/strict-upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data; boundary=$boundary',
        },
        body: hugeBody,
      );
      fileTooLarge.expectStatus(413);
      expect(fileTooLarge.jsonMap()['code'], 'FILE_TOO_LARGE');

      // Disallowed MIME type.
      final badMime = await app.request(
        method: 'POST',
        path: '/strict-upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data; boundary=$boundary',
        },
        body: _buildMultipartBody(
          boundary,
          <({String headers, List<int> content})>[
            (
              headers:
                  'Content-Disposition: form-data; name="doc"; filename="ok.png"\r\n'
                      'Content-Type: application/pdf',
              content: Uint8List(8),
            ),
          ],
        ),
      );
      badMime.expectStatus(400);
      expect(badMime.jsonMap()['code'], 'DISALLOWED_MIME_TYPE');

      // Disallowed extension despite allowed MIME type.
      final badExt = await app.request(
        method: 'POST',
        path: '/strict-upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data; boundary=$boundary',
        },
        body: _buildMultipartBody(
          boundary,
          <({String headers, List<int> content})>[
            (
              headers:
                  'Content-Disposition: form-data; name="doc"; filename="fake.exe"\r\n'
                      'Content-Type: image/png',
              content: Uint8List(8),
            ),
          ],
        ),
      );
      badExt.expectStatus(400);
      expect(badExt.jsonMap()['code'], 'DISALLOWED_FILE_EXTENSION');

      // Missing boundary / truncated payload.
      final missingBoundary = await app.request(
        method: 'POST',
        path: '/strict-upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data',
        },
        body: exeBody,
      );
      missingBoundary.expectStatus(400);
      expect(missingBoundary.jsonMap()['code'], 'MISSING_MULTIPART_BOUNDARY');

      final truncatedBody = utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="a"\r\n\r\nhello',
      );
      final truncated = await app.request(
        method: 'POST',
        path: '/strict-upload',
        headers: const <String, String>{
          'content-type': 'multipart/form-data; boundary=$boundary',
        },
        body: truncatedBody,
      );
      truncated.expectStatus(400);
      expect(truncated.jsonMap()['code'], 'MALFORMED_MULTIPART');
    });
  });
}
