import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('ZestDtoGenerator code generation', () {
    test('generates fromJson, toJson, validate, schema, and registry helpers',
        () {
      const source = '''
import 'package:zest/zest.dart';

enum UserRole { admin, member }

@ZestDto()
class AddressDto {
  const AddressDto({
    required this.city,
    this.postalCode,
  });

  @Required()
  final String city;

  @Pattern(r'^\\d{4,6}\$')
  final String? postalCode;
}

@ZestDto()
class CreateUserDto with ZestModel {
  const CreateUserDto({
    required this.email,
    required this.age,
    required this.createdAt,
    required this.address,
    required this.tags,
    this.role = UserRole.member,
    this.nickname,
  });

  @Required()
  @Email()
  final String email;

  @Min(18)
  @Max(120)
  final int age;

  @JsonKey(name: 'created_at')
  final DateTime createdAt;

  final AddressDto address;

  final List<String> tags;

  final UserRole role;

  @MinLength(3)
  final String? nickname;
}
''';

      const generator = ZestDtoGenerator();
      final generated = generator.generateFromSource(
        source,
        partOf: 'create_user_dto.dart',
      );

      expect(generated, contains("part of 'create_user_dto.dart';"));
      expect(
        generated,
        contains('AddressDto _\$AddressDtoFromJson(Map<String, dynamic> json)'),
      );
      expect(
        generated,
        contains(
            'CreateUserDto _\$CreateUserDtoFromJson(Map<String, dynamic> json)'),
      );
      expect(
        generated,
        contains("createdAt: DateTime.parse(json['created_at'] as String),"),
      );
      expect(
        generated,
        contains(
          "address: _\$AddressDtoFromJson(json['address'] as Map<String, dynamic>),",
        ),
      );
      expect(
        generated,
        contains(
          "role: json['role'] == null ? UserRole.member : UserRole.values.byName(json['role'] as String),",
        ),
      );
      expect(
        generated,
        contains(
          "nickname: json['nickname'] == null ? null : json['nickname'] as String,",
        ),
      );
      expect(
        generated,
        contains("'created_at': instance.createdAt.toIso8601String(),"),
      );
      expect(
        generated,
        contains("'address': _\$AddressDtoToJson(instance.address),"),
      );
      expect(
        generated,
        contains("'role': instance.role.name,"),
      );
      expect(
        generated,
        contains("Rules.email().validate('email', instance.email, context);"),
      );
      expect(
        generated,
        contains("Rules.min(18).validate('age', instance.age, context);"),
      );
      expect(
        generated,
        contains(
          "context.mergePrefixed('address', _\$AddressDtoValidate(instance.address).errors);",
        ),
      );
      expect(
        generated,
        contains('final ZestSchema _\$CreateUserDtoSchema = ZestSchema('),
      );
      expect(
        generated,
        contains(
          'registry.register<CreateUserDto>(_\$CreateUserDtoFromJson, schema: _\$CreateUserDtoSchema);',
        ),
      );
      expect(generated, contains('void registerZestDtos(Zest app)'));
    });

    test('supports List<NestedDto> and nullable DateTime/Enum fields', () {
      const source = '''
@ZestDto()
class LineItemDto {
  const LineItemDto({required this.sku});
  @Required()
  final String sku;
}

@ZestDto()
class OrderDto {
  const OrderDto({required this.items, this.shippedAt});
  final List<LineItemDto> items;
  final DateTime? shippedAt;
}
''';

      final generated = const ZestDtoGenerator().generateFromSource(
        source,
        includeImports: true,
      );

      expect(generated, contains("import 'package:zest/zest.dart';"));
      expect(
        generated,
        contains(
          "items: (json['items'] as List<dynamic>).map((dynamic e) => _\$LineItemDtoFromJson(e as Map<String, dynamic>)).toList(),",
        ),
      );
      expect(
        generated,
        contains(
          "'items': instance.items.map((LineItemDto e) => _\$LineItemDtoToJson(e)).toList(),",
        ),
      );
      expect(
        generated,
        contains(
          "context.mergePrefixed('items[\$i]', _\$LineItemDtoValidate(itemsItems[i]).errors);",
        ),
      );
      expect(
        generated,
        contains("'shippedAt': instance.shippedAt?.toIso8601String(),"),
      );
      expect(
        generated,
        contains('Rules.listOfSchema(_\$LineItemDtoSchema)'),
      );
    });
  });
}
