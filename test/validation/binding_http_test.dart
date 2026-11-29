import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _CreateUserDto with ZestModel {
  _CreateUserDto({
    required this.email,
    required this.age,
    required this.createdAt,
  });

  factory _CreateUserDto.fromJson(Map<String, dynamic> json) {
    return _CreateUserDto(
      email: json['email'] as String,
      age: (json['age'] as num).toInt(),
      createdAt: json['createdAt'] == null
          ? DateTime.utc(2026, 1, 1)
          : DateTime.parse(json['createdAt'] as String),
    );
  }

  static final ZestSchema schema = ZestSchema(<String, List<FieldRule>>{
    'email': <FieldRule>[Rules.required(), Rules.email()],
    'age': <FieldRule>[Rules.required(), Rules.min(18), Rules.max(120)],
    'createdAt': <FieldRule>[Rules.isString()],
  });

  final String email;
  final int age;
  final DateTime createdAt;

  @override
  ValidationResult validate() {
    final ctx = ValidationContext();
    if (email.endsWith('@blocked.example')) {
      ctx.addError('email', 'Email domain is blocked.');
    }
    return ctx.toResult();
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'email': email,
        'age': age,
        'createdAt': createdAt.toIso8601String(),
      };
}

Map<String, dynamic> _decode(String raw) =>
    jsonDecode(raw) as Map<String, dynamic>;

void main() {
  group('ZestRequest binding, query validation, and DTO serialization', () {
    test('bindBody<T>() returns typed DTO or 422 ValidationException over HTTP',
        () async {
      final app = Zest(
        config: ZestConfig.empty(),
        handleSignals: false,
      )
        ..registerDto<_CreateUserDto>(
          _CreateUserDto.fromJson,
          schema: _CreateUserDto.schema,
        )
        ..post('/users', (ZestRequest req) async {
          final dto = await req.bindBody<_CreateUserDto>();
          return ZestResponse.json(dto, statusCode: 201);
        })
        ..post('/raw-schema', (ZestRequest req) async {
          final data = await req.validateBody(
            ZestSchema(<String, List<FieldRule>>{
              'title': <FieldRule>[Rules.required(), Rules.minLength(3)],
            }),
          );
          return ZestResponse.json(data);
        })
        ..get('/items', (ZestRequest req) {
          final query = req.validateQuery(
            ZestSchema(<String, List<FieldRule>>{
              'page': <FieldRule>[Rules.required(), Rules.min(1)],
              'active': <FieldRule>[Rules.isBool()],
              'zip': <FieldRule>[Rules.pattern(r'^\d{5}$')],
              'tag': <FieldRule>[
                Rules.listOf(<FieldRule>[Rules.minLength(2)]),
              ],
            }),
          );
          return ZestResponse.json(query);
        });

      await app.listen(host: '127.0.0.1', port: 0);
      addTearDown(app.shutdown);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1. Valid DTO payload + ZestSerializable auto-serialization in response.
      final validReq = await client.post('127.0.0.1', app.port!, '/users');
      validReq.write(
        jsonEncode(<String, dynamic>{
          'email': 'monir@zest.dev',
          'age': 26,
          'createdAt': '2026-11-29T12:00:00.000Z',
        }),
      );
      final validRes = await validReq.close();
      final validJson = _decode(await utf8.decodeStream(validRes));
      expect(validRes.statusCode, equals(201));
      expect(validJson['email'], equals('monir@zest.dev'));
      expect(validJson['age'], equals(26));
      expect(validJson['createdAt'], equals('2026-11-29T12:00:00.000Z'));

      // 2. Invalid schema payload -> 422 with structured fieldErrors.
      final invalidSchemaReq =
          await client.post('127.0.0.1', app.port!, '/users');
      invalidSchemaReq.write(
        jsonEncode(<String, dynamic>{
          'email': 'invalid',
          'age': 12,
        }),
      );
      final invalidSchemaRes = await invalidSchemaReq.close();
      final invalidSchemaJson =
          _decode(await utf8.decodeStream(invalidSchemaRes));
      expect(invalidSchemaRes.statusCode, equals(422));
      expect(invalidSchemaJson['code'], equals('VALIDATION_ERROR'));
      final details = invalidSchemaJson['details'] as Map<String, dynamic>;
      final fieldErrors = details['fieldErrors'] as Map<String, dynamic>;
      expect(
        fieldErrors['email'],
        equals(<String>['Must be a valid email address.']),
      );
      expect(fieldErrors['age'], equals(<String>['Must be at least 18.']));

      // 3. Domain-level ZestValidatable check after deserialization -> 422.
      final blockedReq = await client.post('127.0.0.1', app.port!, '/users');
      blockedReq.write(
        jsonEncode(<String, dynamic>{
          'email': 'user@blocked.example',
          'age': 30,
        }),
      );
      final blockedRes = await blockedReq.close();
      final blockedJson = _decode(await utf8.decodeStream(blockedRes));
      expect(blockedRes.statusCode, equals(422));
      final blockedDetails = blockedJson['details'] as Map<String, dynamic>;
      final blockedErrors =
          blockedDetails['fieldErrors'] as Map<String, dynamic>;
      expect(
        blockedErrors['email'],
        equals(<String>['Email domain is blocked.']),
      );

      // 4. validateBody strips extra fields & validates directly.
      final schemaReq =
          await client.post('127.0.0.1', app.port!, '/raw-schema');
      schemaReq.write('{"title":"Hello","extra":"dropped"}');
      final schemaRes = await schemaReq.close();
      expect(schemaRes.statusCode, equals(200));
      expect(
        _decode(await utf8.decodeStream(schemaRes)),
        equals(<String, dynamic>{'title': 'Hello'}),
      );

      // 5. Query coercion & validation (?page=2&active=true&zip=00421&tag=dart).
      final queryReq = await client.get(
        '127.0.0.1',
        app.port!,
        '/items?page=2&active=true&zip=00421&tag=dart',
      );
      final queryRes = await queryReq.close();
      final queryJson = _decode(await utf8.decodeStream(queryRes));
      expect(queryRes.statusCode, equals(200));
      expect(queryJson['page'], equals(2));
      expect(queryJson['active'], equals(true));
      expect(queryJson['zip'], equals('00421'));
      expect(queryJson['tag'], equals(<String>['dart']));

      // Invalid query -> 422.
      final badQueryReq = await client.get(
        '127.0.0.1',
        app.port!,
        '/items?page=0&active=notbool&tag=x',
      );
      final badQueryRes = await badQueryReq.close();
      final badQueryJson = _decode(await utf8.decodeStream(badQueryRes));
      expect(badQueryRes.statusCode, equals(422));
      final badQueryFields = (badQueryJson['details']
          as Map<String, dynamic>)['fieldErrors'] as Map<String, dynamic>;
      expect(badQueryFields.containsKey('page'), isTrue);
      expect(badQueryFields.containsKey('active'), isTrue);
      expect(badQueryFields.containsKey('tag[0]'), isTrue);
    });

    test('ZestResponse.json serializes nested ZestSerializable, DateTime, Enum',
        () {
      final dto = _CreateUserDto(
        email: 'a@b.com',
        age: 20,
        createdAt: DateTime.utc(2026, 5, 1),
      );

      final resp = ZestResponse.json(<String, dynamic>{
        'users': <_CreateUserDto>[dto],
        'env': ZestEnv.prod,
        'timestamp': DateTime.utc(2026, 5, 2),
      });

      final parsed = _decode(utf8.decode(resp.bodyBytes!));
      expect(
        parsed,
        equals(<String, dynamic>{
          'users': <Map<String, dynamic>>[dto.toJson()],
          'env': 'prod',
          'timestamp': '2026-05-02T00:00:00.000Z',
        }),
      );
    });
  });
}
