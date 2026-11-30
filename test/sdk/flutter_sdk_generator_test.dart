import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('FlutterSdkGenerator model and client generation', () {
    test(
        'generates null-safe models, client methods, token hook, and structured error handling',
        () {
      final router = ZestRouter();

      final createOrderSchema = ZestSchema(<String, List<FieldRule>>{
        'customer_id': <FieldRule>[Rules.required(), Rules.isString()],
        'total_amount': <FieldRule>[
          Rules.required(),
          Rules.isNum(),
          Rules.min(0)
        ],
        'note': <FieldRule>[Rules.isString()],
        'shipping': <FieldRule>[
          Rules.required(),
          Rules.nested(
            ZestSchema(<String, List<FieldRule>>{
              'city': <FieldRule>[Rules.required()],
              'default': <FieldRule>[Rules.isBool()],
            }),
          ),
        ],
        'items': <FieldRule>[
          Rules.required(),
          Rules.listOfSchema(
            ZestSchema(<String, List<FieldRule>>{
              'sku': <FieldRule>[Rules.required()],
              'qty': <FieldRule>[Rules.required(), Rules.isInt(), Rules.min(1)],
            }),
          ),
        ],
      });

      final orderResponseSchema = ZestSchema(<String, List<FieldRule>>{
        'id': <FieldRule>[Rules.required(), Rules.uuid()],
        'status': <FieldRule>[Rules.required()],
      });

      router.post(
        '/orders',
        (ZestRequest req) => ZestResponse.empty(),
        operationId: 'createOrder',
        summary: 'Place a new order',
        requestSchema: createOrderSchema,
        responseSchema: orderResponseSchema,
        requestSchemaName: 'CreateOrderDto',
        responseSchemaName: 'OrderDto',
        requiresAuth: true,
        successStatusCode: 201,
      );

      router.get(
        '/orders/:orderId',
        (ZestRequest req) => ZestResponse.empty(),
        operationId: 'getOrder',
        querySchema: ZestSchema(<String, List<FieldRule>>{
          'expand': <FieldRule>[Rules.isBool()],
        }),
        responseSchema: orderResponseSchema,
        responseSchemaName: 'OrderDto',
      );

      router.delete(
        '/orders/:orderId',
        (ZestRequest req) => ZestResponse.empty(),
        operationId: 'deleteOrder',
        requiresAuth: true,
      );

      final doc = OpenApiGenerator.fromRouter(
        router,
        info: const OpenApiInfo(title: 'Orders API', version: '1.2.0'),
        servers: const <OpenApiServer>[
          OpenApiServer(url: 'https://orders.zest.dev'),
        ],
      ).build();

      final sdk = FlutterSdkGenerator(
        config: FlutterSdkConfig(
          packageName: 'orders_sdk',
          clientClassName: 'OrdersApiClient',
        ),
      );
      final files = sdk.generateFilesFromDocument(doc);

      expect(files.containsKey('pubspec.yaml'), isTrue);
      expect(files.containsKey('lib/orders_sdk.dart'), isTrue);
      expect(files.containsKey('lib/src/core/api_types.dart'), isTrue);
      expect(
          files.containsKey('lib/src/client/orders_api_client.dart'), isTrue);
      expect(files.containsKey('lib/src/models/create_order_dto.dart'), isTrue);
      expect(
        files.containsKey('lib/src/models/create_order_dto_shipping.dart'),
        isTrue,
      );
      expect(
        files.containsKey('lib/src/models/create_order_dto_item.dart'),
        isTrue,
      );
      expect(files.containsKey('lib/src/models/order_dto.dart'), isTrue);

      final createModel = files['lib/src/models/create_order_dto.dart']!;
      expect(createModel, contains('final String customerId;'));
      expect(createModel, contains('final double totalAmount;'));
      expect(createModel, contains('final String? note;'));
      expect(createModel, contains('final CreateOrderDtoShipping shipping;'));
      expect(createModel, contains('final List<CreateOrderDtoItem> items;'));
      expect(createModel, contains("'customer_id': customerId"));
      expect(createModel, contains('CreateOrderDto copyWith('));

      // Reserved Dart keyword `default` is sanitized safely in model code.
      final shippingModel =
          files['lib/src/models/create_order_dto_shipping.dart']!;
      expect(shippingModel, contains('final bool? defaultValue;'));
      expect(shippingModel, contains("json['default'] as bool?"));

      final clientCode = files['lib/src/client/orders_api_client.dart']!;
      expect(clientCode, contains('class OrdersApiClient'));
      expect(
          clientCode, contains("String baseUrl = 'https://orders.zest.dev'"));
      expect(clientCode, contains('final TokenProvider? tokenProvider;'));
      expect(clientCode,
          contains("mergedHeaders['Authorization'] = 'Bearer \$token';"));
      expect(clientCode, contains('Future<OrderDto> createOrder({'));
      expect(clientCode, contains('required CreateOrderDto body,'));
      expect(clientCode, contains('Future<OrderDto> getOrder({'));
      expect(clientCode, contains('required String orderId,'));
      expect(clientCode,
          contains(r'/orders/${Uri.encodeComponent(orderId.toString())}'));
      expect(clientCode, contains('Future<void> deleteOrder({'));

      final apiTypes = files['lib/src/core/api_types.dart']!;
      expect(apiTypes, contains('class ZestApiException implements Exception'));
      expect(
          apiTypes, contains('final Map<String, List<String>> fieldErrors;'));
      expect(apiTypes, contains('sealed class ZestApiResult<T>'));
    });

    test('generated Dart SDK files pass dart analyze cleanly with zero issues',
        () async {
      final app = Zest(handleSignals: false);
      app.post(
        '/accounts',
        (ZestRequest req) => ZestResponse.empty(),
        operationId: 'createAccount',
        requestSchema: ZestSchema(<String, List<FieldRule>>{
          'email': <FieldRule>[Rules.required(), Rules.email()],
          'age': <FieldRule>[Rules.isInt()],
        }),
        responseSchema: ZestSchema(<String, List<FieldRule>>{
          'id': <FieldRule>[Rules.required()],
          'createdAt': <FieldRule>[Rules.isString()],
        }),
        requestSchemaName: 'CreateAccountRequest',
        responseSchemaName: 'AccountResponse',
      );
      app.get(
        '/accounts/:id',
        (ZestRequest req) => ZestResponse.empty(),
        operationId: 'getAccount',
        responseSchema: ZestSchema(<String, List<FieldRule>>{
          'id': <FieldRule>[Rules.required()],
        }),
        responseSchemaName: 'AccountResponse',
        requiresAuth: true,
      );

      final gen = OpenApiGenerator.fromApp(
        app,
        info: const OpenApiInfo(title: 'Accounts API', version: '1.0.0'),
      );
      final files = const FlutterSdkGenerator().generateFilesFromGenerator(gen);

      final tempDir = await Directory.systemTemp.createTemp('zest_sdk_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      for (final entry in files.entries) {
        final target = File(p.join(tempDir.path, entry.key));
        await target.parent.create(recursive: true);
        await target.writeAsString(entry.value);
      }

      final analyzeResult = await Process.run(
        Platform.resolvedExecutable,
        <String>['analyze', tempDir.path],
      );
      expect(
        analyzeResult.exitCode,
        equals(0),
        reason:
            'Generated SDK failed dart analyze:\n${analyzeResult.stdout}\n${analyzeResult.stderr}',
      );
    });
  });
}
