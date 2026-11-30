import 'package:meta/meta.dart';

import '../validation/rules.dart';
import '../validation/schema.dart';
import '../validation/validator.dart';

/// Immutable OpenAPI 3.0.3 schema definition (`Schema Object`).
///
/// Can be constructed manually or derived with zero reflection from a
/// [ZestSchema] via [OpenApiSchemaDef.fromZestSchema].
@immutable
class OpenApiSchemaDef {
  /// Creates an [OpenApiSchemaDef].
  const OpenApiSchemaDef({
    this.type,
    this.format,
    this.description,
    this.properties,
    this.requiredFields = const <String>[],
    this.items,
    this.minLength,
    this.maxLength,
    this.minimum,
    this.maximum,
    this.minItems,
    this.maxItems,
    this.pattern,
    this.enumValues,
    this.nullable,
    this.additionalProperties,
    this.example,
    this.ref,
  });

  /// Creates a `$ref` reference to `#/components/schemas/$schemaName`.
  const OpenApiSchemaDef.ref(String schemaName, {this.description})
      : ref = '#/components/schemas/$schemaName',
        type = null,
        format = null,
        properties = null,
        requiredFields = const <String>[],
        items = null,
        minLength = null,
        maxLength = null,
        minimum = null,
        maximum = null,
        minItems = null,
        maxItems = null,
        pattern = null,
        enumValues = null,
        nullable = null,
        additionalProperties = null,
        example = null;

  /// Creates a string schema.
  const OpenApiSchemaDef.string({
    this.format,
    this.description,
    this.minLength,
    this.maxLength,
    this.pattern,
    this.enumValues,
    this.nullable,
    this.example,
  })  : type = 'string',
        properties = null,
        requiredFields = const <String>[],
        items = null,
        minimum = null,
        maximum = null,
        minItems = null,
        maxItems = null,
        additionalProperties = null,
        ref = null;

  /// Creates an integer schema.
  const OpenApiSchemaDef.integer({
    this.format,
    this.description,
    this.minimum,
    this.maximum,
    this.enumValues,
    this.nullable,
    this.example,
  })  : type = 'integer',
        properties = null,
        requiredFields = const <String>[],
        items = null,
        minLength = null,
        maxLength = null,
        minItems = null,
        maxItems = null,
        pattern = null,
        additionalProperties = null,
        ref = null;

  /// Creates a floating-point / numeric schema.
  const OpenApiSchemaDef.number({
    this.format,
    this.description,
    this.minimum,
    this.maximum,
    this.enumValues,
    this.nullable,
    this.example,
  })  : type = 'number',
        properties = null,
        requiredFields = const <String>[],
        items = null,
        minLength = null,
        maxLength = null,
        minItems = null,
        maxItems = null,
        pattern = null,
        additionalProperties = null,
        ref = null;

  /// Creates a boolean schema.
  const OpenApiSchemaDef.boolean({
    this.description,
    this.nullable,
    this.example,
  })  : type = 'boolean',
        format = null,
        properties = null,
        requiredFields = const <String>[],
        items = null,
        minLength = null,
        maxLength = null,
        minimum = null,
        maximum = null,
        minItems = null,
        maxItems = null,
        pattern = null,
        enumValues = null,
        additionalProperties = null,
        ref = null;

  /// Creates an array schema whose elements match [items].
  const OpenApiSchemaDef.array(
    this.items, {
    this.description,
    this.minItems,
    this.maxItems,
    this.nullable,
    this.example,
  })  : type = 'array',
        format = null,
        properties = null,
        requiredFields = const <String>[],
        minLength = null,
        maxLength = null,
        minimum = null,
        maximum = null,
        pattern = null,
        enumValues = null,
        additionalProperties = null,
        ref = null;

  /// Creates an object schema mapping property names to child schemas.
  const OpenApiSchemaDef.object(
    this.properties, {
    this.requiredFields = const <String>[],
    this.description,
    this.additionalProperties,
    this.nullable,
    this.example,
  })  : type = 'object',
        format = null,
        items = null,
        minLength = null,
        maxLength = null,
        minimum = null,
        maximum = null,
        minItems = null,
        maxItems = null,
        pattern = null,
        enumValues = null,
        ref = null;

  /// Derives an OpenAPI 3.0.3 object [OpenApiSchemaDef] from a [ZestSchema]
  /// without reflection.
  factory OpenApiSchemaDef.fromZestSchema(
    ZestSchema schema, {
    String? description,
  }) {
    final properties = <String, OpenApiSchemaDef>{};
    final requiredList = <String>[];

    for (final entry in schema.fields.entries) {
      final (fieldSchema, isRequired) = _fieldRulesToSchema(entry.value);
      properties[entry.key] = fieldSchema;
      if (isRequired) {
        requiredList.add(entry.key);
      }
    }

    return OpenApiSchemaDef.object(
      Map<String, OpenApiSchemaDef>.unmodifiable(properties),
      requiredFields: List<String>.unmodifiable(requiredList),
      description: description,
      additionalProperties: schema.rejectUnknownFields ? false : null,
    );
  }

  /// Coerces either an [OpenApiSchemaDef] or a [ZestSchema] into an
  /// [OpenApiSchemaDef], throwing [ArgumentError] for unsupported values.
  static OpenApiSchemaDef? coerce(Object? schema,
      {String paramName = 'schema'}) {
    if (schema == null) {
      return null;
    }
    if (schema is OpenApiSchemaDef) {
      return schema;
    }
    if (schema is ZestSchema) {
      return OpenApiSchemaDef.fromZestSchema(schema);
    }
    throw ArgumentError.value(
      schema,
      paramName,
      'Expected ZestSchema or OpenApiSchemaDef.',
    );
  }

  /// OpenAPI type (`string`, `integer`, `number`, `boolean`, `array`, `object`).
  final String? type;

  /// Optional OpenAPI format (`email`, `uri`, `uuid`, `date-time`, etc.).
  final String? format;

  /// Human-readable description.
  final String? description;

  /// Object property definitions keyed by JSON property name.
  final Map<String, OpenApiSchemaDef>? properties;

  /// Required property names on object schemas.
  final List<String> requiredFields;

  /// Element schema for array schemas.
  final OpenApiSchemaDef? items;

  /// Minimum string length (`minLength`).
  final int? minLength;

  /// Maximum string length (`maxLength`).
  final int? maxLength;

  /// Minimum inclusive numeric bound (`minimum`).
  final num? minimum;

  /// Maximum inclusive numeric bound (`maximum`).
  final num? maximum;

  /// Minimum array element count (`minItems`).
  final int? minItems;

  /// Maximum array element count (`maxItems`).
  final int? maxItems;

  /// Regex pattern constraint (`pattern`).
  final String? pattern;

  /// Allowed enumerated values (`enum`).
  final List<Object?>? enumValues;

  /// Whether `null` values are allowed (`nullable`).
  final bool? nullable;

  /// Optional OpenAPI `additionalProperties` boolean constraint.
  final bool? additionalProperties;

  /// Optional example value.
  final Object? example;

  /// JSON Reference (`$ref`) pointing into `components.schemas`.
  final String? ref;

  /// Serializes this schema into a valid OpenAPI 3.0.3 JSON map.
  Map<String, dynamic> toJson() {
    if (ref != null) {
      return <String, dynamic>{
        r'$ref': ref,
        if (description != null) 'description': description,
      };
    }

    return <String, dynamic>{
      if (type != null) 'type': type,
      if (format != null) 'format': format,
      if (description != null) 'description': description,
      if (nullable != null) 'nullable': nullable,
      if (requiredFields.isNotEmpty) 'required': requiredFields,
      if (properties != null)
        'properties': properties!.map(
          (String key, OpenApiSchemaDef schema) =>
              MapEntry<String, dynamic>(key, schema.toJson()),
        ),
      if (items != null) 'items': items!.toJson(),
      if (minLength != null) 'minLength': minLength,
      if (maxLength != null) 'maxLength': maxLength,
      if (minimum != null) 'minimum': minimum,
      if (maximum != null) 'maximum': maximum,
      if (minItems != null) 'minItems': minItems,
      if (maxItems != null) 'maxItems': maxItems,
      if (pattern != null) 'pattern': pattern,
      if (enumValues != null) 'enum': enumValues,
      if (additionalProperties != null)
        'additionalProperties': additionalProperties,
      if (example != null) 'example': example,
    };
  }

  static (OpenApiSchemaDef, bool) _fieldRulesToSchema(List<FieldRule> rules) {
    var isRequired = false;
    String? explicitType;
    String? format;
    int? minLength;
    int? maxLength;
    num? minimum;
    num? maximum;
    String? pattern;
    List<Object?>? enumValues;
    ZestSchema? nestedSchema;
    List<FieldRule>? elementRules;
    var sawNumber = false;
    var sawInteger = false;
    var sawBoolean = false;
    var sawString = false;

    for (final rule in rules) {
      if (rule is NestedSchemaRule) {
        nestedSchema = rule.schema;
      }
      if (rule is ListFieldRule) {
        elementRules = rule.elementRules;
      }
      if (rule is SchemaAwareFieldRule) {
        final d = rule.describeSchema();
        if (d.isRequired) {
          isRequired = true;
        }
        switch (d.type) {
          case 'boolean':
            sawBoolean = true;
          case 'integer':
            sawInteger = true;
          case 'number':
            sawNumber = true;
          case 'string':
            sawString = true;
          case 'object':
            explicitType ??= 'object';
          case 'array':
            explicitType ??= 'array';
        }
        format ??= d.format;
        if (d.minLength != null) {
          minLength = minLength == null
              ? d.minLength
              : (d.minLength! > minLength ? d.minLength : minLength);
        }
        if (d.maxLength != null) {
          maxLength = maxLength == null
              ? d.maxLength
              : (d.maxLength! < maxLength ? d.maxLength : maxLength);
        }
        if (d.minimum != null) {
          minimum = minimum == null
              ? d.minimum
              : (d.minimum! > minimum ? d.minimum : minimum);
        }
        if (d.maximum != null) {
          maximum = maximum == null
              ? d.maximum
              : (d.maximum! < maximum ? d.maximum : maximum);
        }
        pattern ??= d.pattern;
        enumValues ??= d.enumValues;
        nestedSchema ??= d.nestedSchema;
        elementRules ??= d.elementRules;
      } else if (rule is StringFieldRule) {
        sawString = true;
      }
    }

    if (nestedSchema != null) {
      return (OpenApiSchemaDef.fromZestSchema(nestedSchema), isRequired);
    }

    if (elementRules != null) {
      final (itemSchema, _) = _fieldRulesToSchema(elementRules);
      return (
        OpenApiSchemaDef.array(
          itemSchema,
          minItems: minLength,
          maxItems: maxLength,
        ),
        isRequired,
      );
    }

    final resolvedType = _resolveScalarType(
      explicitType: explicitType,
      sawBoolean: sawBoolean,
      sawInteger: sawInteger,
      sawNumber: sawNumber,
      sawString: sawString,
      enumValues: enumValues,
    );

    return (
      OpenApiSchemaDef(
        type: resolvedType,
        format: format,
        minLength: resolvedType == 'string' ? minLength : null,
        maxLength: resolvedType == 'string' ? maxLength : null,
        minimum: minimum,
        maximum: maximum,
        pattern: pattern,
        enumValues: enumValues,
      ),
      isRequired,
    );
  }

  static String _resolveScalarType({
    required String? explicitType,
    required bool sawBoolean,
    required bool sawInteger,
    required bool sawNumber,
    required bool sawString,
    required List<Object?>? enumValues,
  }) {
    if (sawBoolean) {
      return 'boolean';
    }
    if (sawInteger) {
      return 'integer';
    }
    if (sawNumber) {
      return 'number';
    }
    if (sawString || explicitType == 'string') {
      return 'string';
    }
    if (enumValues != null) {
      for (final value in enumValues) {
        if (value is bool) {
          return 'boolean';
        }
        if (value is int) {
          return 'integer';
        }
        if (value is num) {
          return 'number';
        }
        if (value != null) {
          return 'string';
        }
      }
    }
    return explicitType ?? 'string';
  }
}

/// Route-level documentation, schema, and security metadata registered with
/// Zest routes and consumed by `OpenApiGenerator`.
@immutable
class OpenApiRouteMeta {
  /// Creates an [OpenApiRouteMeta] descriptor for an HTTP endpoint.
  OpenApiRouteMeta({
    required String method,
    required this.path,
    this.operationId,
    this.summary,
    this.description,
    Iterable<String> tags = const <String>[],
    Object? requestSchema,
    this.querySchema,
    Object? responseSchema,
    this.requestSchemaName,
    this.responseSchemaName,
    bool? requiresAuth,
    Iterable<String> roles = const <String>[],
    this.successStatusCode,
    this.excludeFromOpenApi = false,
  })  : method = method.trim().toUpperCase(),
        tags = List<String>.unmodifiable(tags),
        requestSchema = OpenApiSchemaDef.coerce(
          requestSchema,
          paramName: 'requestSchema',
        ),
        responseSchema = OpenApiSchemaDef.coerce(
          responseSchema,
          paramName: 'responseSchema',
        ),
        roles = List<String>.unmodifiable(roles),
        requiresAuth = requiresAuth ?? roles.isNotEmpty;

  /// Uppercase HTTP verb (`GET`, `POST`, etc.).
  final String method;

  /// Registered Zest route pattern (e.g., `/users/:userId`).
  final String path;

  /// Optional explicit OpenAPI `operationId` (auto-derived when omitted).
  final String? operationId;

  /// Short human-readable summary shown in Swagger UI.
  final String? summary;

  /// Longer endpoint description.
  final String? description;

  /// Grouping tags for OpenAPI and generated client organization.
  final List<String> tags;

  /// Optional JSON request body schema.
  final OpenApiSchemaDef? requestSchema;

  /// Optional URL query parameter validation schema.
  final ZestSchema? querySchema;

  /// Optional JSON success response schema.
  final OpenApiSchemaDef? responseSchema;

  /// Optional schema component name for [requestSchema] in `components.schemas`.
  final String? requestSchemaName;

  /// Optional schema component name for [responseSchema] in
  /// `components.schemas`.
  final String? responseSchemaName;

  /// Whether this route requires Bearer authentication.
  final bool requiresAuth;

  /// Optional required RBAC roles (implies [requiresAuth]).
  final List<String> roles;

  /// Optional explicit HTTP success status code (defaults to `200`, or `204`
  /// on `DELETE` without a [responseSchema]).
  final int? successStatusCode;

  /// Whether to omit this route from OpenAPI output (e.g., docs routes).
  final bool excludeFromOpenApi;
}
