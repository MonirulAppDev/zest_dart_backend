import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _CreateOrderPayload implements ZestSerializable {
  const _CreateOrderPayload(this.sku, this.qty);

  final String sku;
  final int qty;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'sku': sku,
        'qty': qty,
      };
}

class _OrderSummary {
  const _OrderSummary({required this.id, required this.total});

  factory _OrderSummary.fromJson(Map<String, dynamic> json) => _OrderSummary(
        id: json['id'] as String,
        total: (json['total'] as num).toInt(),
      );

  final String id;
  final int total;
}

class _SpyInterceptor extends HttpClientInterceptor {
  _SpyInterceptor(this.events);

  final List<String> events;

  @override
  HttpClientRequestOptions onRequest(HttpClientRequestOptions options) {
    events.add('onRequest:${options.method}:${options.pathOrUrl}');
    return options.copyWith(
      headers: <String, String>{
        ...options.headers,
        'x-api-client': 'zest-http',
      },
    );
  }

  @override
  HttpClientResponseData onResponse(
    HttpClientRequestOptions request,
    HttpClientResponseData response,
  ) {
    events.add('onResponse:${response.statusCode}');
    return response;
  }

  @override
  void onError(
    HttpClientRequestOptions request,
    Object error,
    StackTrace stackTrace,
  ) {
    events.add('onError:${error.runtimeType}');
  }
}

void main() {
  group('ZestHttpClient', () {
    test(
        'supports getJson, postJson with DTO, baseUrl path preservation, and ZestContext + custom interceptors',
        () async {
      final events = <String>[];
      final seenRequests =
          <({Uri uri, Map<String, String> headers, String? body})>[];

      final client = ZestHttpClient(
        baseUrl: 'https://api.example.test/v2',
        defaultHeaders: const <String, String>{'Authorization': 'Bearer tok-1'},
        interceptors: <HttpClientInterceptor>[
          const ZestContextCorrelationInterceptor(),
          _SpyInterceptor(events),
        ],
        executor: (
          HttpClientRequestOptions req,
          Uri uri,
          Uint8List? bodyBytes,
          Duration? timeout,
        ) async {
          seenRequests.add((
            uri: uri,
            headers: req.headers,
            body: bodyBytes == null ? null : utf8.decode(bodyBytes),
          ));
          if (req.method == 'GET') {
            return HttpClientResponseData.json(
              const <String, dynamic>{'id': 'ord-9', 'total': 450},
              uri: uri,
            );
          }
          return HttpClientResponseData.json(
            const <String, dynamic>{'id': 'ord-10', 'total': 900},
            statusCode: HttpStatus.created,
            uri: uri,
          );
        },
      );
      addTearDown(client.dispose);

      await ZestContext.runWith<void>(
        ZestContextData(
          requestId: 'req-zest-1',
          correlationId: 'corr-zest-99',
        ),
        () async {
          final order = await client.getJson<_OrderSummary>(
            '/orders/ord-9',
            query: const <String, String>{'expand': 'items'},
            decode: (Object? json) =>
                _OrderSummary.fromJson(json! as Map<String, dynamic>),
          );
          expect(order.id, 'ord-9');
          expect(order.total, 450);

          final created =
              await client.postJson<_CreateOrderPayload, _OrderSummary>(
            '/orders',
            body: const _CreateOrderPayload('SKU-42', 2),
            decode: (Object? json) =>
                _OrderSummary.fromJson(json! as Map<String, dynamic>),
          );
          expect(created.id, 'ord-10');
          expect(created.total, 900);
        },
      );

      expect(seenRequests, hasLength(2));
      expect(
        seenRequests[0].uri.toString(),
        'https://api.example.test/v2/orders/ord-9?expand=items',
      );
      expect(seenRequests[0].headers['authorization'], 'Bearer tok-1');
      expect(seenRequests[0].headers['x-request-id'], 'req-zest-1');
      expect(seenRequests[0].headers['x-correlation-id'], 'corr-zest-99');
      expect(seenRequests[0].headers['x-api-client'], 'zest-http');

      expect(
          seenRequests[1].uri.toString(), 'https://api.example.test/v2/orders');
      expect(
        jsonDecode(seenRequests[1].body!),
        const <String, dynamic>{'sku': 'SKU-42', 'qty': 2},
      );
      expect(events, <String>[
        'onRequest:GET:/orders/ord-9',
        'onResponse:200',
        'onRequest:POST:/orders',
        'onResponse:201',
      ]);
    });

    test(
        'integrates RetryPolicy, CircuitBreaker, and throws ZestHttpClientException on 4xx/5xx',
        () async {
      final events = <String>[];
      var attemptCount = 0;

      // 1. Retry recovers from 2 transient 503 responses and succeeds on 3rd attempt.
      final retryingClient = ZestHttpClient(
        baseUrl: 'https://payments.example.test',
        retryPolicy: RetryPolicy(
          maxAttempts: 3,
          initialDelay: const Duration(milliseconds: 2),
          backoffStrategy: BackoffStrategy.fixed,
        ),
        interceptors: <HttpClientInterceptor>[_SpyInterceptor(events)],
        executor: (
          HttpClientRequestOptions _,
          Uri uri,
          Uint8List? __,
          Duration? ___,
        ) async {
          attemptCount++;
          if (attemptCount < 3) {
            return HttpClientResponseData(
              statusCode: HttpStatus.serviceUnavailable,
              bodyBytes: Uint8List.fromList(utf8.encode('upstream busy')),
              uri: uri,
            );
          }
          return HttpClientResponseData.json(
            const <String, dynamic>{'ok': true},
            uri: uri,
          );
        },
      );
      addTearDown(retryingClient.dispose);

      final okMap = await retryingClient.getJson<Map<String, dynamic>>(
        '/ping',
        decode: (Object? json) => json! as Map<String, dynamic>,
      );
      expect(okMap['ok'], isTrue);
      expect(attemptCount, 3);

      // 2. Non-2xx without retry throws ZestHttpClientException and notifies onError,
      //    while CircuitBreaker opens after threshold failures.
      final breaker = CircuitBreaker(
        name: 'payments-api',
        failureThreshold: 2,
        openDuration: const Duration(seconds: 30),
      );
      var failingCalls = 0;
      final failingClient = ZestHttpClient(
        baseUrl: 'https://payments.example.test',
        circuitBreaker: breaker,
        interceptors: <HttpClientInterceptor>[_SpyInterceptor(events)],
        executor: (
          HttpClientRequestOptions _,
          Uri uri,
          Uint8List? __,
          Duration? ___,
        ) async {
          failingCalls++;
          return HttpClientResponseData(
            statusCode: HttpStatus.notFound,
            bodyBytes: Uint8List.fromList(utf8.encode('{"error":"missing"}')),
            uri: uri,
          );
        },
      );
      addTearDown(failingClient.dispose);

      for (var i = 0; i < 2; i++) {
        await expectLater(
          failingClient.get('/missing'),
          throwsA(
            isA<ZestHttpClientException>()
                .having((ZestHttpClientException e) => e.statusCode,
                    'statusCode', 404)
                .having(
                  (ZestHttpClientException e) => e.responseBody,
                  'responseBody',
                  '{"error":"missing"}',
                ),
          ),
        );
      }
      expect(breaker.state, CircuitState.open);
      expect(failingCalls, 2);

      // 3rd call is short-circuited immediately without hitting executor.
      await expectLater(
        failingClient.get('/missing'),
        throwsA(isA<CircuitOpenException>()),
      );
      expect(failingCalls, 2);
      expect(
          events.where((String e) => e.startsWith('onError:')), hasLength(3));
    });
  });
}
