import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

import '../../example/task_tracker_api/bin/server.dart' as ref_app;

void main() {
  group('Zest full-stack Task Tracker API end-to-end', () {
    test(
        'exercises health, OpenAPI, Flutter SDK gen, JWT/RBAC, DTO validation, DB, cache, isolate pool, WS/SSE, circuit breaker, logs, and clean shutdown',
        () async {
      final logBuffer = StringBuffer();
      var failWebhook = false;

      final app = await ref_app.createTaskTrackerApp(
        config: ZestConfig(overrides: <String, String>{
          'SHUTDOWN_TIMEOUT_MS': '2000',
        }),
        handleSignals: false,
        rateLimitPerMinute: 200,
        logSink: logBuffer,
        webhookDispatcher: (String event, Map<String, dynamic> payload) async {
          if (failWebhook) {
            throw TimeoutException('webhook timeout');
          }
        },
      );

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      Future<(int, Map<String, dynamic>, HttpHeaders)> sendJson(
        String method,
        String path, {
        Object? body,
        String? bearerToken,
        String? requestId,
      }) async {
        final req = await client.open(method, '127.0.0.1', app.port!, path);
        if (bearerToken != null) {
          req.headers.set('Authorization', 'Bearer $bearerToken');
        }
        if (requestId != null) {
          req.headers.set('X-Request-Id', requestId);
        }
        if (body != null) {
          req.headers.set('Content-Type', 'application/json; charset=utf-8');
          req.add(utf8.encode(jsonEncode(body)));
        }
        final res = await req.close();
        final rawText = await utf8.decodeStream(res);
        final decoded = rawText.trim().isEmpty
            ? <String, dynamic>{}
            : jsonDecode(rawText) as Map<String, dynamic>;
        return (res.statusCode, decoded, res.headers);
      }

      // 1. Health & Readiness probes
      final (healthCode, healthBody, _) = await sendJson('GET', '/health');
      expect(healthCode, equals(200));
      expect(healthBody['status'], equals('ok'));

      final (readyCode, readyBody, _) = await sendJson('GET', '/ready');
      expect(readyCode, equals(200));
      expect(readyBody['status'], equals('ok'));
      final readyChecks = readyBody['checks'] as Map<String, dynamic>;
      expect((readyChecks['database'] as Map<String, dynamic>)['status'],
          equals('ok'));
      expect((readyChecks['cache'] as Map<String, dynamic>)['status'],
          equals('ok'));

      // 2. OpenAPI JSON + Swagger UI + Flutter SDK generation from live spec
      final (specCode, specJson, _) = await sendJson('GET', '/openapi.json');
      expect(specCode, equals(200));
      expect(specJson['openapi'], equals('3.0.3'));
      final paths = specJson['paths'] as Map<String, dynamic>;
      expect(paths.containsKey('/auth/login'), isTrue);
      expect(paths.containsKey('/api/v1/tasks'), isTrue);
      expect(paths.containsKey('/api/v1/tasks/{id}'), isTrue);

      final sdkFiles = FlutterSdkGenerator(
        config: FlutterSdkConfig(
          packageName: 'task_tracker_sdk',
          clientClassName: 'TaskTrackerClient',
        ),
      ).generateFiles(specJson);
      expect(sdkFiles.containsKey('lib/task_tracker_sdk.dart'), isTrue);
      expect(
        sdkFiles['lib/src/client/task_tracker_client.dart'],
        contains('class TaskTrackerClient'),
      );

      // 3. Unauthenticated & invalid credentials check (401)
      final (unauthCode, unauthBody, _) =
          await sendJson('GET', '/api/v1/tasks');
      expect(unauthCode, equals(401));
      expect(unauthBody['code'], equals('MISSING_AUTH_TOKEN'));

      final (badLoginCode, badLoginBody, _) = await sendJson(
        'POST',
        '/auth/login',
        body: <String, dynamic>{'username': 'alice', 'password': 'wrong'},
      );
      expect(badLoginCode, equals(401));
      expect(badLoginBody['code'], equals('INVALID_CREDENTIALS'));

      // 4. Login as alice (member) & admin
      final (aliceLoginCode, aliceTokens, _) = await sendJson(
        'POST',
        '/auth/login',
        body: <String, dynamic>{'username': 'alice', 'password': 'alice-pass'},
      );
      expect(aliceLoginCode, equals(200));
      final aliceToken = aliceTokens['accessToken'] as String;

      final (adminLoginCode, adminTokens, _) = await sendJson(
        'POST',
        '/auth/login',
        body: <String, dynamic>{'username': 'admin', 'password': 'admin-pass'},
      );
      expect(adminLoginCode, equals(200));
      final adminToken = adminTokens['accessToken'] as String;

      // 5. Validation error (422) on bad CreateTaskDto payload
      final (invalidTaskCode, invalidTaskBody, _) = await sendJson(
        'POST',
        '/api/v1/tasks',
        bearerToken: aliceToken,
        body: <String, dynamic>{'title': 'a', 'priority': 99},
      );
      expect(invalidTaskCode, equals(422));
      expect(invalidTaskBody['code'], equals('VALIDATION_ERROR'));
      final fieldErrors = (invalidTaskBody['details']
          as Map<String, dynamic>)['fieldErrors'] as Map<String, dynamic>;
      expect(fieldErrors.containsKey('title'), isTrue);
      expect(fieldErrors.containsKey('priority'), isTrue);

      // 6. Connect WebSocket & SSE subscribers before task mutations
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${app.port}/ws/tasks',
      );
      addTearDown(ws.close);
      final wsMessages = <Map<String, dynamic>>[];
      final wsDone = Completer<void>();
      final wsSub = ws.listen(
        (dynamic raw) {
          wsMessages.add(jsonDecode(raw as String) as Map<String, dynamic>);
        },
        onDone: () {
          if (!wsDone.isCompleted) {
            wsDone.complete();
          }
        },
      );
      addTearDown(wsSub.cancel);

      final sseReq = await client.get('127.0.0.1', app.port!, '/sse/tasks');
      final sseRes = await sseReq.close();
      expect(sseRes.statusCode, equals(200));
      final sseChunks = <String>[];
      final sseDone = Completer<void>();
      final sseSub = sseRes.transform(utf8.decoder).listen(
        sseChunks.add,
        onDone: () {
          if (!sseDone.isCompleted) {
            sseDone.complete();
          }
        },
      );
      addTearDown(sseSub.cancel);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(wsMessages.first['event'], equals('connected'));

      // 7. Create 2 tasks + update 1 task -> verify DB, WS, SSE, Cache, IsolatePool
      final (createCode1, created1, _) = await sendJson(
        'POST',
        '/api/v1/tasks',
        bearerToken: aliceToken,
        requestId: 'e2e-create-1',
        body: <String, dynamic>{
          'title': 'Write documentation',
          'priority': 3,
        },
      );
      expect(createCode1, equals(201));
      final task1Id = created1['id'] as int;
      expect(created1['ownerId'], equals('user-alice'));
      expect(created1['webhookDelivered'], isTrue);

      final (createCode2, created2, _) = await sendJson(
        'POST',
        '/api/v1/tasks',
        bearerToken: aliceToken,
        body: <String, dynamic>{
          'title': 'Deploy production release',
          'priority': 5,
        },
      );
      expect(createCode2, equals(201));
      final task2Id = created2['id'] as int;

      final (patchCode, patched, _) = await sendJson(
        'PATCH',
        '/api/v1/tasks/$task1Id',
        bearerToken: aliceToken,
        body: <String, dynamic>{'status': 'done'},
      );
      expect(patchCode, equals(200));
      expect(patched['status'], equals('done'));

      // Verify both WebSocket and SSE received task.created & task.updated.
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        wsMessages
            .any((Map<String, dynamic> m) => m['event'] == 'task.created'),
        isTrue,
      );
      expect(
        wsMessages
            .any((Map<String, dynamic> m) => m['event'] == 'task.updated'),
        isTrue,
      );
      final sseWire = sseChunks.join();
      expect(sseWire, contains('event: task.created'));
      expect(sseWire, contains('event: task.updated'));

      // Verify request-scoped trace token differs across requests & cache hits work.
      final (listCode1, listBody1, listHeaders1) =
          await sendJson('GET', '/api/v1/tasks', bearerToken: aliceToken);
      final (listCode2, listBody2, listHeaders2) =
          await sendJson('GET', '/api/v1/tasks', bearerToken: aliceToken);
      expect(listCode1, equals(200));
      expect(listCode2, equals(200));
      expect(listBody1['count'], equals(2));
      expect(listBody2['count'], equals(2));
      expect(
        listHeaders1.value('x-trace-token'),
        isNot(equals(listHeaders2.value('x-trace-token'))),
      );
      expect((app.cache as MemoryCache).hits, greaterThanOrEqualTo(1));

      // 8. IsolatePool analytics report endpoint
      final (reportCode, reportBody, _) = await sendJson(
        'POST',
        '/api/v1/tasks/report',
        bearerToken: aliceToken,
      );
      expect(reportCode, equals(200));
      expect(reportBody['totalTasks'], equals(2));
      expect(reportBody['openTasks'], equals(1));
      expect(reportBody['completedTasks'], equals(1));
      expect(reportBody['completionRate'], equals(0.5));

      // 9. RBAC role check: alice (member) gets 403 on DELETE, admin gets 204.
      final (memberDelCode, memberDelBody, _) = await sendJson(
        'DELETE',
        '/api/v1/tasks/$task2Id',
        bearerToken: aliceToken,
      );
      expect(memberDelCode, equals(403));
      expect(memberDelBody['code'], equals('INSUFFICIENT_ROLE'));

      final (adminDelCode, _, _) = await sendJson(
        'DELETE',
        '/api/v1/tasks/$task2Id',
        bearerToken: adminToken,
      );
      expect(adminDelCode, equals(204));

      // 10. CircuitBreaker shielding failing webhook dispatcher cleanly.
      failWebhook = true;
      for (var i = 0; i < 2; i++) {
        final (code, body, _) = await sendJson(
          'POST',
          '/api/v1/tasks',
          bearerToken: aliceToken,
          body: <String, dynamic>{'title': 'Webhook trip $i'},
        );
        expect(code, equals(201));
        expect(body['webhookDelivered'], isFalse);
      }
      expect(app.resolve<CircuitBreaker>().state, equals(CircuitState.open));

      // 11. Metrics & redacted structured JSON logs
      final (metricsCode, metricsBody, _) = await sendJson('GET', '/metrics');
      expect(metricsCode, equals(200));
      expect(metricsBody['totalRequests'], greaterThan(10));

      final logLines = LineSplitter.split(logBuffer.toString().trim()).toList();
      final createLog = logLines
          .map((String line) => jsonDecode(line) as Map<String, dynamic>)
          .firstWhere(
            (Map<String, dynamic> entry) =>
                entry['requestId'] == 'e2e-create-1',
          );
      expect(createLog['statusCode'], equals(201));
      expect(
        (createLog['headers'] as Map<String, dynamic>)['authorization'],
        equals('[REDACTED]'),
      );

      // 12. Graceful shutdown closes active WS & SSE connections without timeout
      await app.shutdown();
      await Future.wait<void>(<Future<void>>[
        wsDone.future.timeout(const Duration(seconds: 2)),
        sseDone.future.timeout(const Duration(seconds: 2)),
      ]);
      expect(app.shutdownTimedOut, isFalse);
    });
  });
}
