import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('Built-in FieldRules and ZestSchema', () {
    test('validates required, string formats, numeric bounds, and custom rules',
        () {
      final schema = ZestSchema(<String, List<FieldRule>>{
        'email': <FieldRule>[Rules.required(), Rules.email()],
        'website': <FieldRule>[Rules.url()],
        'id': <FieldRule>[Rules.uuid()],
        'username': <FieldRule>[
          Rules.required(),
          Rules.minLength(3),
          Rules.maxLength(12),
          Rules.pattern(r'^[a-z0-9_]+$', message: 'Alphanumeric only.'),
        ],
        'age': <FieldRule>[Rules.min(18), Rules.max(120)],
        'role': <FieldRule>[
          Rules.oneOf(const <String>['user', 'admin']),
        ],
        'evenNumber': <FieldRule>[
          Rules.custom((Object? v) {
            if (v is int && v.isEven) {
              return null;
            }
            return 'Must be an even integer.';
          }),
        ],
      });

      final valid = schema.validate(<String, dynamic>{
        'email': 'dev@zest.io',
        'website': 'https://zest.io/docs',
        'id': '550e8400-e29b-41d4-a716-446655440000',
        'username': 'zest_dev',
        'age': 25,
        'role': 'admin',
        'evenNumber': 4,
      });
      expect(valid.isValid, isTrue);
      expect(valid.errors, isEmpty);

      // Multi-error aggregation across all rules on a single pass.
      final invalid = schema.validate(<String, dynamic>{
        'email': 'not-an-email',
        'website': 'ftp://invalid',
        'id': 'bad-uuid',
        'username': 'A!',
        'age': 15,
        'role': 'guest',
        'evenNumber': 3,
      });

      expect(invalid.isInvalid, isTrue);
      expect(invalid.errors['email'],
          equals(<String>['Must be a valid email address.']));
      expect(
          invalid.errors['website'], equals(<String>['Must be a valid URL.']));
      expect(invalid.errors['id'], equals(<String>['Must be a valid UUID.']));
      expect(
        invalid.errors['username'],
        equals(<String>[
          'Must have length of at least 3.',
          'Alphanumeric only.',
        ]),
      );
      expect(invalid.errors['age'], equals(<String>['Must be at least 18.']));
      expect(
        invalid.errors['role'],
        equals(<String>['Must be one of: user, admin.']),
      );
      expect(
        invalid.errors['evenNumber'],
        equals(<String>['Must be an even integer.']),
      );
    });

    test('optional non-required rules skip null values cleanly', () {
      final schema = ZestSchema(<String, List<FieldRule>>{
        'age': <FieldRule>[Rules.min(18), Rules.max(120)],
        'tags': <FieldRule>[
          Rules.listOf(<FieldRule>[Rules.minLength(2)]),
        ],
      });

      expect(schema.validate(const <String, dynamic>{}).isValid, isTrue);
    });

    test('aggregates nested dot-notation and list bracket error paths', () {
      final profileSchema = ZestSchema(<String, List<FieldRule>>{
        'bio': <FieldRule>[Rules.required(), Rules.minLength(10)],
      });

      final itemSchema = ZestSchema(<String, List<FieldRule>>{
        'sku': <FieldRule>[Rules.required(), Rules.minLength(4)],
        'price': <FieldRule>[Rules.required(), Rules.min(0.01)],
      });

      final orderSchema = ZestSchema(<String, List<FieldRule>>{
        'profile': <FieldRule>[Rules.required(), Rules.nested(profileSchema)],
        'tags': <FieldRule>[
          Rules.listOf(<FieldRule>[Rules.minLength(2)]),
        ],
        'items': <FieldRule>[
          Rules.required(),
          Rules.minLength(1),
          Rules.listOfSchema(itemSchema),
        ],
      });

      final result = orderSchema.validate(<String, dynamic>{
        'profile': <String, dynamic>{
          'bio': 'short',
          'extraSecret': true,
        },
        'tags': <dynamic>['dart', 'x'],
        'items': <dynamic>[
          <String, dynamic>{'sku': '', 'price': 0},
          <String, dynamic>{'sku': 'ABCD', 'price': 10},
        ],
      });

      expect(result.isInvalid, isTrue);
      expect(
        result.errors['profile.bio'],
        equals(<String>['Must have length of at least 10.']),
      );
      expect(
        result.errors['tags[1]'],
        equals(<String>['Must have length of at least 2.']),
      );
      expect(
        result.errors['items[0].sku'],
        equals(<String>[
          'This field is required.',
          'Must have length of at least 4.',
        ]),
      );
      expect(
        result.errors['items[0].price'],
        equals(<String>['Must be at least 0.01.']),
      );
      expect(result.errors.containsKey('items[1].sku'), isFalse);

      expect(
        () => result.throwIfInvalid(),
        throwsA(
          isA<ValidationException>()
              .having((e) => e.statusCode, 'statusCode', 422)
              .having((e) => e.fieldErrors['profile.bio'], 'profile.bio',
                  isNotNull),
        ),
      );
    });

    test('sanitizes nested objects and optionally rejects unknown fields', () {
      final addressSchema = ZestSchema(<String, List<FieldRule>>{
        'city': <FieldRule>[Rules.required()],
      });
      final userSchema = ZestSchema(<String, List<FieldRule>>{
        'email': <FieldRule>[Rules.required(), Rules.email()],
        'address': <FieldRule>[Rules.nested(addressSchema)],
      });

      final sanitized = userSchema.validateOrThrow(<String, dynamic>{
        'email': 'a@b.com',
        'isAdmin': true,
        'address': <String, dynamic>{
          'city': 'Dhaka',
          'internalCode': 999,
        },
      });

      expect(
        sanitized,
        equals(<String, dynamic>{
          'email': 'a@b.com',
          'address': <String, dynamic>{'city': 'Dhaka'},
        }),
      );

      final strictSchema = ZestSchema(
        <String, List<FieldRule>>{
          'name': <FieldRule>[Rules.required()],
        },
        rejectUnknownFields: true,
      );

      final strictResult = strictSchema.validate(<String, dynamic>{
        'name': 'Zest',
        'extra': 1,
      });
      expect(strictResult.isInvalid, isTrue);
      expect(
        strictResult.errors['extra'],
        equals(<String>['Unknown field is not allowed.']),
      );
    });
  });
}
