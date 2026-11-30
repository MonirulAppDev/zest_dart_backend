import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('ProblemDetails RFC 9457 model & formatter', () {
    test('serializes default about:blank and prevents reserved key overwrite',
        () {
      final problem = ProblemDetails(
        title: 'Custom Problem',
        status: HttpStatus.badRequest,
        detail: 'Missing required field.',
        instance: '/api/items',
        extensions: <String, dynamic>{
          'hint': 'Pass ?limit=10',
          // Reserved members must not overwrite core RFC 9457 fields.
          'type': 'https://evil.example/overwrite',
          'status': 999,
          'title': 'Fake Title',
        },
      );

      final json = problem.toJson();
      expect(json['type'], 'about:blank');
      expect(json['title'], 'Custom Problem');
      expect(json['status'], 400);
      expect(json['detail'], 'Missing required field.');
      expect(json['instance'], '/api/items');
      expect(json['hint'], 'Pass ?limit=10');

      final res = ZestResponse.problem(problem);
      expect(res.statusCode, 400);
      expect(res.contentType, 'application/problem+json; charset=utf-8');
    });

    test(
        'converts NotFoundException and ValidationException with errors extension',
        () {
      final notFound = ProblemDetails.fromException(
        NotFoundException(message: 'Order #42 was not found.'),
        instance: '/orders/42',
      );
      final nfJson = notFound.toJson();
      expect(nfJson['type'], 'https://zest.dev/problems/not-found');
      expect(nfJson['title'], 'Not Found');
      expect(nfJson['status'], 404);
      expect(nfJson['detail'], 'Order #42 was not found.');
      expect(nfJson['instance'], '/orders/42');
      expect(nfJson['code'], 'NOT_FOUND');
      expect(nfJson.containsKey('errors'), isFalse);

      final validation = ProblemDetails.fromException(
        ValidationException(
          fieldErrors: <String, List<String>>{
            'email': <String>['must be a valid email address'],
            'age': <String>['must be at least 18'],
          },
          details: <String, dynamic>{
            'source': 'body',
            'stackTrace': 'line 42 internal trace',
          },
        ),
        instance: '/users',
        isProduction: true,
      );
      final valJson = validation.toJson();
      expect(valJson['type'], 'https://zest.dev/problems/validation-error');
      expect(valJson['title'], 'Unprocessable Content');
      expect(valJson['status'], 422);
      expect(valJson['code'], 'VALIDATION_ERROR');
      expect(valJson['instance'], '/users');
      expect(valJson['source'], 'body');
      expect(valJson.containsKey('stackTrace'), isFalse);
      expect(valJson.containsKey('fieldErrors'), isFalse);
      expect(
        valJson['errors'],
        <String, List<String>>{
          'email': <String>['must be a valid email address'],
          'age': <String>['must be at least 18'],
        },
      );
    });

    test('sanitizes 5xx details and trace extensions in production mode', () {
      final exception = InternalServerException(
        message: 'PostgreSQL connection string leaked: postgres://user:pass@db',
        details: <String, dynamic>{
          'stackTrace': '#0 SecretService.connect (secret.dart:12)',
          'host': '10.0.1.9',
        },
      );

      final devProblem = ProblemDetails.fromException(
        exception,
        instance: '/admin/sync',
        isProduction: false,
      );
      expect(devProblem.detail, contains('PostgreSQL'));
      expect(devProblem.extensions?['host'], '10.0.1.9');

      final prodProblem = ProblemDetails.fromException(
        exception,
        instance: '/admin/sync',
        isProduction: true,
      );
      expect(prodProblem.status, 500);
      expect(prodProblem.title, 'Internal Server Error');
      expect(prodProblem.code, 'INTERNAL_SERVER_ERROR');
      expect(prodProblem.detail, 'Internal server error');
      expect(prodProblem.extensions, isNull);
      final encoded = prodProblem.toJsonString();
      expect(encoded, isNot(contains('PostgreSQL')));
      expect(encoded, isNot(contains('SecretService')));
      expect(encoded, isNot(contains('10.0.1.9')));
    });
  });

  group('Zest ErrorFormatMode integration', () {
    test(
        'serves RFC 9457 application/problem+json across zero-port and HTTP server',
        () async {
      final prodConfig = ZestConfig.empty(
        overrides: const <String, String>{'APP_ENV': 'production'},
      );
      expect(prodConfig.isProduction, isTrue);

      final userSchema = ZestSchema(<String, List<FieldRule>>{
        'email': <FieldRule>[Rules.required(), Rules.email()],
        'age': <FieldRule>[Rules.required(), Rules.min(18)],
      });

      final capturedErrors = <Object>[];
      final app = Zest(
        config: prodConfig,
        handleSignals: false,
        errorFormat: ErrorFormatMode.problemJson,
      );
      addTearDown(app.shutdown);

      app.use(
        recoverMiddleware(
          onError: (Object error, StackTrace _) => capturedErrors.add(error),
        ),
      );

      app.post('/users', (ZestRequest req) async {
        final data = await req.validateBody(userSchema);
        return ZestResponse.json(data, statusCode: HttpStatus.created);
      });

      app.get('/items/:id', (ZestRequest req) {
        throw NotFoundException(message: 'Item ${req.param('id')} missing');
      });

      app.get('/secret-crash', (ZestRequest req) {
        throw InternalServerException(
          message: 'Internal DB password failure',
          details: <String, dynamic>{'stackTrace': 'trace.dart:99'},
        );
      });

      app.get('/unhandled-crash', (ZestRequest req) {
        throw StateError('sensitive internal failure');
      });

      app.get('/limited', (ZestRequest req) {
        throw TooManyRequestsException(retryAfterSeconds: 30);
      });

      // Zero-port checks.
      final validationRes = await app.request(
        method: 'POST',
        path: '/users',
        body: <String, dynamic>{'email': 'not-an-email', 'age': 12},
      );
      validationRes.expectStatus(HttpStatus.unprocessableEntity);
      expect(
        validationRes.header(HttpHeaders.contentTypeHeader),
        'application/problem+json; charset=utf-8',
      );
      final valBody = validationRes.jsonMap();
      expect(valBody['type'], 'https://zest.dev/problems/validation-error');
      expect(valBody['title'], 'Unprocessable Content');
      expect(valBody['status'], 422);
      expect(valBody['instance'], '/users');
      expect(valBody['code'], 'VALIDATION_ERROR');
      final errorsMap = valBody['errors'] as Map<String, dynamic>;
      expect(errorsMap.keys, containsAll(<String>['email', 'age']));

      final notFoundRes = await app.request(path: '/items/99');
      notFoundRes.expectStatus(404);
      expect(notFoundRes.jsonMap()['instance'], '/items/99');
      expect(notFoundRes.jsonMap()['detail'], 'Item 99 missing');

      final unmatchedRes = await app.request(path: '/does-not-exist');
      unmatchedRes.expectStatus(404);
      expect(unmatchedRes.jsonMap()['type'],
          'https://zest.dev/problems/not-found');

      final methodNotAllowedRes =
          await app.request(method: 'DELETE', path: '/users');
      methodNotAllowedRes.expectStatus(405);
      expect(methodNotAllowedRes.header(HttpHeaders.allowHeader), 'POST');
      expect(
        methodNotAllowedRes.jsonMap()['type'],
        'https://zest.dev/problems/method-not-allowed',
      );

      final limitedRes = await app.request(path: '/limited');
      limitedRes.expectStatus(429);
      expect(limitedRes.header(HttpHeaders.retryAfterHeader), '30');

      final secretCrashRes = await app.request(path: '/secret-crash');
      secretCrashRes.expectStatus(500);
      expect(secretCrashRes.bodyText, isNot(contains('DB password')));
      expect(secretCrashRes.bodyText, isNot(contains('trace.dart')));
      expect(secretCrashRes.jsonMap()['detail'], 'Internal server error');

      final unhandledRes = await app.request(path: '/unhandled-crash');
      unhandledRes.expectStatus(500);
      expect(
          unhandledRes.bodyText, isNot(contains('sensitive internal failure')));
      expect(capturedErrors, hasLength(1));

      // Verify live ZestServer also honors ErrorFormatMode.problemJson & config.isProduction.
      await app.listen(host: '127.0.0.1', port: 0);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final httpReq = await client.getUrl(
        Uri.parse('http://127.0.0.1:${app.port}/secret-crash'),
      );
      final httpRes = await httpReq.close();
      final httpBody = await utf8.decoder.bind(httpRes).join();
      final decoded = jsonDecode(httpBody) as Map<String, dynamic>;

      expect(httpRes.statusCode, 500);
      expect(
        httpRes.headers.contentType?.mimeType,
        'application/problem+json',
      );
      expect(
          decoded['type'], 'https://zest.dev/problems/internal-server-error');
      expect(decoded['detail'], 'Internal server error');
      expect(decoded['instance'], '/secret-crash');
      expect(httpBody, isNot(contains('DB password')));
    });

    test('defaults to zestJson format while still redacting 5xx in production',
        () async {
      final prodConfig = ZestConfig.empty(
        overrides: const <String, String>{'ZEST_ENV': 'prod'},
      );
      final app = Zest(config: prodConfig, handleSignals: false);
      addTearDown(app.shutdown);

      app.get('/fail', (ZestRequest req) {
        throw InternalServerException(
          message: 'secret host 192.168.0.10 failed',
          details: <String, dynamic>{'stackTrace': 'secret trace'},
        );
      });

      final res = await app.request(path: '/fail');
      res.expectStatus(500);
      expect(
        res.header(HttpHeaders.contentTypeHeader),
        'application/json; charset=utf-8',
      );
      final body = res.jsonMap();
      expect(body['statusCode'], 500);
      expect(body['code'], 'INTERNAL_SERVER_ERROR');
      expect(body['message'], 'Internal server error');
      expect(body.containsKey('details'), isFalse);
      expect(res.bodyText, isNot(contains('192.168.0.10')));
    });
  });
}
