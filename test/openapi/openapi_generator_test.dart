import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('OpenApiSchemaDef and ZestSchema rule mapping', () {
    test(
        'maps ZestSchema field rules, nested objects, and arrays into OpenAPI 3.0 schemas',
        () {
      final addressSchema = ZestSchema(<String, List<FieldRule>>{
        'city': <FieldRule>[Rules.required(), Rules.minLength(2)],
        'zip': <FieldRule>[Rules.pattern(r'^\d{5}$')],
      });

      final createUserSchema = ZestSchema(
        <String, List<FieldRule>>{
          'email': <FieldRule>[Rules.required(), Rules.email()],
          'username': <FieldRule>[
            Rules.required(),
            Rules.minLength(3),
            Rules.maxLength(30),
          ],
          'age': <FieldRule>[Rules.isInt(), Rules.min(18), Rules.max(120)],
          'score': <FieldRule>[Rules.isNum(), Rules.min(0.0), Rules.max(100.0)],
          'active': <FieldRule>[Rules.isBool()],
          'role': <FieldRule>[
            Rules.oneOf(<String>['member', 'admin']),
          ],
          'address': <FieldRule>[Rules.nested(addressSchema)],
          'tags': <FieldRule>[
            Rules.listOf(<FieldRule>[Rules.isString(), Rules.minLength(1)]),
            Rules.minLength(1),
          ],
        },
        rejectUnknownFields: true,
      );

      final openApiSchema = OpenApiSchemaDef.fromZestSchema(createUserSchema);
      final map = openApiSchema.toJson();

      expect(map['type'], equals('object'));
      expect(map['additionalProperties'], isFalse);
      expect(map['required'], equals(<String>['email', 'username']));

      final props = map['properties'] as Map<String, dynamic>;
      expect(
        props['email'],
        equals(<String, dynamic>{'type': 'string', 'format': 'email'}),
      );
      expect(
        props['username'],
        equals(<String, dynamic>{
          'type': 'string',
          'minLength': 3,
          'maxLength': 30,
        }),
      );
      expect(
        props['age'],
        equals(<String, dynamic>{
          'type': 'integer',
          'minimum': 18,
          'maximum': 120,
        }),
      );
      expect(
        props['score'],
        equals(<String, dynamic>{
          'type': 'number',
          'minimum': 0.0,
          'maximum': 100.0,
        }),
      );
      expect(props['active'], equals(<String, dynamic>{'type': 'boolean'}));
      expect(
        props['role'],
        equals(<String, dynamic>{
          'type': 'string',
          'enum': <String>['member', 'admin'],
        }),
      );

      final nestedAddr = props['address'] as Map<String, dynamic>;
      expect(nestedAddr['type'], equals('object'));
      expect(nestedAddr['required'], equals(<String>['city']));
      final addrProps = nestedAddr['properties'] as Map<String, dynamic>;
      expect(
          addrProps['zip'],
          equals(<String, dynamic>{
            'type': 'string',
            'pattern': r'^\d{5}$',
          }));

      final tags = props['tags'] as Map<String, dynamic>;
      expect(tags['type'], equals('array'));
      expect(tags['minItems'], equals(1));
      expect(
        tags['items'],
        equals(<String, dynamic>{'type': 'string', 'minLength': 1}),
      );
    });
  });

  group('OpenApiGenerator specification generation and HTTP serving', () {
    test(
        'builds valid OpenAPI 3.0.3 spec with path params, auth security, and ZestException responses',
        () {
      final app = Zest(handleSignals: false);

      final createUserSchema = ZestSchema(<String, List<FieldRule>>{
        'email': <FieldRule>[Rules.required(), Rules.email()],
        'name': <FieldRule>[Rules.required(), Rules.minLength(2)],
      });
      final listQuerySchema = ZestSchema(<String, List<FieldRule>>{
        'page': <FieldRule>[Rules.isInt(), Rules.min(1)],
        'q': <FieldRule>[Rules.isString()],
      });
      final userResponseSchema = ZestSchema(<String, List<FieldRule>>{
        'id': <FieldRule>[Rules.required(), Rules.uuid()],
        'email': <FieldRule>[Rules.required(), Rules.email()],
        'name': <FieldRule>[Rules.required()],
      });

      app.group(
        '/api/users',
        tags: const <String>['Users'],
        requiresAuth: true,
        roles: const <String>['admin'],
        (ZestRouteGroup users) {
          users.get(
            '/',
            (ZestRequest req) => ZestResponse.json(<String, dynamic>{}),
            summary: 'List users',
            querySchema: listQuerySchema,
            responseSchema: OpenApiSchemaDef.array(
              OpenApiSchemaDef.fromZestSchema(userResponseSchema),
            ),
          );

          users.post(
            '/',
            (ZestRequest req) => ZestResponse.json(<String, dynamic>{}),
            summary: 'Create user',
            description: 'Creates a new user record',
            requestSchema: createUserSchema,
            responseSchema: userResponseSchema,
            requestSchemaName: 'CreateUserInput',
            responseSchemaName: 'UserDto',
            successStatusCode: 201,
          );

          users.get(
            '/:userId',
            (ZestRequest req) => ZestResponse.json(<String, dynamic>{}),
            summary: 'Get user by ID',
            responseSchema: userResponseSchema,
            responseSchemaName: 'UserDto',
          );
        },
      );

      // Backward-compatible route call with no OpenAPI kwargs still works.
      app.get('/health', (ZestRequest req) => ZestResponse.text('ok'));

      final spec = OpenApiGenerator.fromApp(
        app,
        info: const OpenApiInfo(
          title: 'Zest Users API',
          version: '2.1.0',
          description: 'Backend API',
        ),
        servers: const <OpenApiServer>[
          OpenApiServer(url: 'https://api.example.com', description: 'Prod'),
        ],
      ).toJsonMap();

      expect(spec['openapi'], equals('3.0.3'));
      final info = spec['info'] as Map<String, dynamic>;
      expect(info['title'], equals('Zest Users API'));
      expect(info['version'], equals('2.1.0'));

      final paths = spec['paths'] as Map<String, dynamic>;
      expect(paths.containsKey('/api/users'), isTrue);
      expect(paths.containsKey('/api/users/{userId}'), isTrue);
      expect(paths.containsKey('/health'), isTrue);

      final createOp = (paths['/api/users'] as Map<String, dynamic>)['post']
          as Map<String, dynamic>;
      expect(createOp['summary'], equals('Create user'));
      expect(createOp['tags'], equals(<String>['Users']));
      expect(
        createOp['security'],
        equals(<Map<String, dynamic>>[
          <String, dynamic>{
            'bearerAuth': <String>['admin'],
          },
        ]),
      );

      final reqBodySchema =
          (((createOp['requestBody'] as Map<String, dynamic>)['content']
                  as Map<String, dynamic>)['application/json']
              as Map<String, dynamic>)['schema'] as Map<String, dynamic>;
      expect(
        reqBodySchema[r'$ref'],
        equals('#/components/schemas/CreateUserInput'),
      );

      final responses = createOp['responses'] as Map<String, dynamic>;
      expect(responses.containsKey('201'), isTrue);
      for (final code in <String>[
        '400',
        '401',
        '403',
        '404',
        '422',
        '429',
        '500'
      ]) {
        expect(responses.containsKey(code), isTrue);
      }

      final getUserOp = (paths['/api/users/{userId}']
          as Map<String, dynamic>)['get'] as Map<String, dynamic>;
      final pathParams = getUserOp['parameters'] as List<dynamic>;
      expect(pathParams, hasLength(1));
      expect(
          pathParams.first,
          equals(<String, dynamic>{
            'name': 'userId',
            'in': 'path',
            'required': true,
            'schema': <String, dynamic>{'type': 'string'},
          }));

      final components = spec['components'] as Map<String, dynamic>;
      final secSchemes = components['securitySchemes'] as Map<String, dynamic>;
      expect(
          secSchemes['bearerAuth'],
          equals(<String, dynamic>{
            'type': 'http',
            'scheme': 'bearer',
            'bearerFormat': 'JWT',
          }));

      final schemas = components['schemas'] as Map<String, dynamic>;
      expect(schemas.containsKey('CreateUserInput'), isTrue);
      expect(schemas.containsKey('UserDto'), isTrue);
      expect(schemas.containsKey('ZestErrorResponse'), isTrue);
      expect(schemas.containsKey('ZestValidationErrorResponse'), isTrue);
    });

    test(
        'serves /openapi.json and Swagger UI HTML over live HTTP via enableOpenApi',
        () async {
      final app = Zest(handleSignals: false);
      app.enableOpenApi(
        info: const OpenApiInfo(
          title: 'Live Order API <v1>',
          version: '1.0.0',
        ),
      );
      app.get(
        '/orders/:orderId',
        (ZestRequest req) => ZestResponse.json(<String, dynamic>{
          'id': req.param('orderId'),
        }),
        summary: 'Fetch order',
        tags: const <String>['Orders'],
      );

      await app.listen(port: 0);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await app.shutdown();
      });

      final specReq = await client.get('127.0.0.1', app.port!, '/openapi.json');
      final specRes = await specReq.close();
      expect(specRes.statusCode, equals(200));
      final specBody = await utf8.decodeStream(specRes);
      final specJson = jsonDecode(specBody) as Map<String, dynamic>;
      expect(specJson['openapi'], equals('3.0.3'));
      final paths = specJson['paths'] as Map<String, dynamic>;
      expect(paths.containsKey('/orders/{orderId}'), isTrue);
      // Docs endpoints themselves are excluded from the spec.
      expect(paths.containsKey('/openapi.json'), isFalse);
      expect(paths.containsKey('/docs'), isFalse);

      final docsReq = await client.get('127.0.0.1', app.port!, '/docs');
      final docsRes = await docsReq.close();
      expect(docsRes.statusCode, equals(200));
      expect(
        docsRes.headers.value(HttpHeaders.contentTypeHeader),
        contains('text/html'),
      );
      final docsHtml = await utf8.decodeStream(docsRes);
      expect(docsHtml, contains('Live Order API &lt;v1&gt;'));
      expect(docsHtml, contains('SwaggerUIBundle'));
      expect(docsHtml, contains('"/openapi.json"'));
    });
  });
}
