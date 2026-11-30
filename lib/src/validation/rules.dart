import 'package:meta/meta.dart';

import 'schema.dart';
import 'validator.dart';

/// Machine-readable constraint descriptor emitted by built-in [Rules] for
/// zero-reflection OpenAPI 3.0 schema generation.
@immutable
class FieldSchemaDescriptor {
  /// Creates a [FieldSchemaDescriptor].
  const FieldSchemaDescriptor({
    this.type,
    this.format,
    this.isRequired = false,
    this.minLength,
    this.maxLength,
    this.minimum,
    this.maximum,
    this.pattern,
    this.enumValues,
    this.nestedSchema,
    this.elementRules,
  });

  /// OpenAPI primitive/container type (`'string'`, `'integer'`, `'number'`,
  /// `'boolean'`, `'array'`, or `'object'`).
  final String? type;

  /// Optional OpenAPI format (`'email'`, `'uri'`, `'uuid'`).
  final String? format;

  /// Whether this rule marks the field as required.
  final bool isRequired;

  /// Minimum length (`minLength` for strings or `minItems` for arrays).
  final int? minLength;

  /// Maximum length (`maxLength` for strings or `maxItems` for arrays).
  final int? maxLength;

  /// Inclusive numeric minimum (`minimum`).
  final num? minimum;

  /// Inclusive numeric maximum (`maximum`).
  final num? maximum;

  /// Regular expression pattern string (`pattern`).
  final String? pattern;

  /// Enumerated allowed values (`enum`).
  final List<Object?>? enumValues;

  /// Nested object schema when present.
  final ZestSchema? nestedSchema;

  /// Element validation rules for array fields.
  final List<FieldRule>? elementRules;
}

/// Optional interface implemented by [FieldRule]s that expose OpenAPI schema
/// constraint metadata without reflection.
abstract interface class SchemaAwareFieldRule implements FieldRule {
  /// Returns structured schema constraint metadata for this rule.
  FieldSchemaDescriptor describeSchema();
}

/// Marker interface for rules that expect a `List` value (used by query
/// parameter coercion to preserve single-item lists like `?tag=a`).
abstract interface class ListFieldRule implements FieldRule {
  /// Rules applied to each element in the list.
  List<FieldRule> get elementRules;
}

/// Marker interface for rules that wrap a nested [ZestSchema].
abstract interface class NestedSchemaRule implements FieldRule {
  /// Nested object schema.
  ZestSchema get schema;
}

/// Marker interface for rules expecting scalar `String` input (preventing
/// numeric/boolean query coercion when a string like `?zip=0042` is wanted).
abstract interface class StringFieldRule implements FieldRule {}

/// Collection of composable, zero-reflection field validation rules.
abstract final class Rules {
  static final RegExp _emailRegex = RegExp(
    r"^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+$",
  );

  static final RegExp _uuidRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// Requires the field to be non-null (and non-blank if [String] unless
  /// [allowBlank] is `true`).
  static FieldRule required({
    String message = 'This field is required.',
    bool allowBlank = false,
  }) {
    return _RequiredRule(message: message, allowBlank: allowBlank);
  }

  /// Validates that a [String], [Iterable], or [Map] has length `>= min`.
  static FieldRule minLength(int min, {String? message}) {
    RangeError.checkNotNegative(min, 'min');
    return _LengthRule(
      min: min,
      message: message ?? 'Must have length of at least $min.',
    );
  }

  /// Validates that a [String], [Iterable], or [Map] has length `<= max`.
  static FieldRule maxLength(int max, {String? message}) {
    RangeError.checkNotNegative(max, 'max');
    return _LengthRule(
      max: max,
      message: message ?? 'Must have length of at most $max.',
    );
  }

  /// Validates that a [num] value is `>= minValue`.
  static FieldRule min(num minValue, {String? message}) {
    return _RangeRule(
      min: minValue,
      message: message ?? 'Must be at least $minValue.',
    );
  }

  /// Validates that a [num] value is `<= maxValue`.
  static FieldRule max(num maxValue, {String? message}) {
    return _RangeRule(
      max: maxValue,
      message: message ?? 'Must be at most $maxValue.',
    );
  }

  /// Validates that a [String] matches a standard email address format.
  static FieldRule email({
    String message = 'Must be a valid email address.',
  }) {
    return _StringPredicateRule(
      (Object? value) {
        if (value is! String || !_emailRegex.hasMatch(value)) {
          return message;
        }
        return null;
      },
      schemaDescriptor: const FieldSchemaDescriptor(
        type: 'string',
        format: 'email',
      ),
    );
  }

  /// Validates that a [String] is a valid URL with one of [schemes].
  static FieldRule url({
    List<String> schemes = const <String>['http', 'https'],
    String message = 'Must be a valid URL.',
  }) {
    final normalizedSchemes =
        schemes.map((String s) => s.toLowerCase()).toSet();
    return _StringPredicateRule(
      (Object? value) {
        if (value is! String) {
          return message;
        }
        final uri = Uri.tryParse(value);
        if (uri == null ||
            !uri.hasScheme ||
            uri.host.isEmpty ||
            !normalizedSchemes.contains(uri.scheme.toLowerCase())) {
          return message;
        }
        return null;
      },
      schemaDescriptor: const FieldSchemaDescriptor(
        type: 'string',
        format: 'uri',
      ),
    );
  }

  /// Validates that a [String] matches canonical UUID format.
  static FieldRule uuid({
    String message = 'Must be a valid UUID.',
  }) {
    return _StringPredicateRule(
      (Object? value) {
        if (value is! String || !_uuidRegex.hasMatch(value)) {
          return message;
        }
        return null;
      },
      schemaDescriptor: const FieldSchemaDescriptor(
        type: 'string',
        format: 'uuid',
      ),
    );
  }

  /// Validates that a [String] matches [regex] (a [RegExp] or regex [String]).
  static FieldRule pattern(
    Pattern regex, {
    String? message,
  }) {
    final compiled = regex is RegExp ? regex : RegExp(regex.toString());
    final errorMessage = message ?? 'Value does not match required pattern.';
    return _StringPredicateRule(
      (Object? value) {
        if (value is! String || !compiled.hasMatch(value)) {
          return errorMessage;
        }
        return null;
      },
      schemaDescriptor: FieldSchemaDescriptor(
        type: 'string',
        pattern: compiled.pattern,
      ),
    );
  }

  /// Validates that the value is contained in [allowedValues].
  static FieldRule oneOf(
    Iterable<Object?> allowedValues, {
    String? message,
  }) {
    final allowedList = List<Object?>.unmodifiable(allowedValues);
    final allowedSet = allowedList.toSet();
    final errorMessage =
        message ?? 'Must be one of: ${allowedList.join(', ')}.';
    return _PredicateRule(
      (Object? value) {
        if (!allowedSet.contains(value)) {
          return errorMessage;
        }
        return null;
      },
      schemaDescriptor: FieldSchemaDescriptor(enumValues: allowedList),
    );
  }

  /// Validates a nested JSON object against [schema], prefixing errors with
  /// dot notation (e.g. `'address.city'`).
  static FieldRule nested(
    ZestSchema schema, {
    String message = 'Must be an object.',
  }) {
    return _NestedSchemaRule(schema, message: message);
  }

  /// Validates a [List] by applying [elementRules] to each element using
  /// bracket indices (e.g. `'items[0]'` or `'items[0].sku'`).
  static FieldRule listOf(
    List<FieldRule> elementRules, {
    String message = 'Must be a list.',
  }) {
    return _ListOfRule(
      List<FieldRule>.unmodifiable(elementRules),
      message: message,
    );
  }

  /// Convenience rule validating a list of nested objects against [schema].
  static FieldRule listOfSchema(ZestSchema schema) {
    return listOf(<FieldRule>[nested(schema)]);
  }

  /// Validates a non-null field with a custom predicate returning an error
  /// message on failure or `null` when valid.
  static FieldRule custom(String? Function(Object? value) validator) {
    return _PredicateRule(validator);
  }

  /// Validates that a non-null field is a [String].
  static FieldRule isString({String message = 'Must be a string.'}) {
    return _StringPredicateRule(
      (Object? value) => value is String ? null : message,
      schemaDescriptor: const FieldSchemaDescriptor(type: 'string'),
    );
  }

  /// Validates that a non-null field is an [int].
  static FieldRule isInt({String message = 'Must be an integer.'}) {
    return _PredicateRule(
      (Object? value) => value is int ? null : message,
      schemaDescriptor: const FieldSchemaDescriptor(type: 'integer'),
    );
  }

  /// Validates that a non-null field is a [num].
  static FieldRule isNum({String message = 'Must be a number.'}) {
    return _PredicateRule(
      (Object? value) => value is num ? null : message,
      schemaDescriptor: const FieldSchemaDescriptor(type: 'number'),
    );
  }

  /// Validates that a non-null field is a [bool].
  static FieldRule isBool({String message = 'Must be a boolean.'}) {
    return _PredicateRule(
      (Object? value) => value is bool ? null : message,
      schemaDescriptor: const FieldSchemaDescriptor(type: 'boolean'),
    );
  }
}

final class _RequiredRule implements SchemaAwareFieldRule {
  const _RequiredRule({
    required this.message,
    required this.allowBlank,
  });

  final String message;
  final bool allowBlank;

  @override
  FieldSchemaDescriptor describeSchema() =>
      const FieldSchemaDescriptor(isRequired: true);

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      context.addError(fieldPath, message);
      return;
    }
    if (value is String &&
        (allowBlank ? value.isEmpty : value.trim().isEmpty)) {
      context.addError(fieldPath, message);
    }
  }
}

final class _PredicateRule implements SchemaAwareFieldRule {
  const _PredicateRule(this.validator, {this.schemaDescriptor});

  final String? Function(Object? value) validator;
  final FieldSchemaDescriptor? schemaDescriptor;

  @override
  FieldSchemaDescriptor describeSchema() =>
      schemaDescriptor ?? const FieldSchemaDescriptor();

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      return;
    }
    final error = validator(value);
    if (error != null) {
      context.addError(fieldPath, error);
    }
  }
}

final class _StringPredicateRule extends _PredicateRule
    implements StringFieldRule {
  const _StringPredicateRule(super.validator, {super.schemaDescriptor});

  @override
  FieldSchemaDescriptor describeSchema() =>
      schemaDescriptor ?? const FieldSchemaDescriptor(type: 'string');
}

final class _LengthRule implements StringFieldRule, SchemaAwareFieldRule {
  const _LengthRule({
    this.min,
    this.max,
    required this.message,
  });

  final int? min;
  final int? max;
  final String message;

  @override
  FieldSchemaDescriptor describeSchema() =>
      FieldSchemaDescriptor(minLength: min, maxLength: max);

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      return;
    }
    final int? length = switch (value) {
      final String s => s.length,
      final Iterable<dynamic> it => it.length,
      final Map<dynamic, dynamic> m => m.length,
      _ => null,
    };
    if (length == null) {
      context.addError(fieldPath, message);
      return;
    }
    if (min != null && length < min!) {
      context.addError(fieldPath, message);
      return;
    }
    if (max != null && length > max!) {
      context.addError(fieldPath, message);
    }
  }
}

final class _RangeRule implements SchemaAwareFieldRule {
  const _RangeRule({
    this.min,
    this.max,
    required this.message,
  });

  final num? min;
  final num? max;
  final String message;

  @override
  FieldSchemaDescriptor describeSchema() => FieldSchemaDescriptor(
        type: 'number',
        minimum: min,
        maximum: max,
      );

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      return;
    }
    if (value is! num) {
      context.addError(fieldPath, 'Must be a number.');
      return;
    }
    if (min != null && value < min!) {
      context.addError(fieldPath, message);
      return;
    }
    if (max != null && value > max!) {
      context.addError(fieldPath, message);
    }
  }
}

final class _NestedSchemaRule
    implements NestedSchemaRule, SchemaAwareFieldRule {
  const _NestedSchemaRule(this.schema, {required this.message});

  @override
  final ZestSchema schema;
  final String message;

  @override
  FieldSchemaDescriptor describeSchema() =>
      FieldSchemaDescriptor(type: 'object', nestedSchema: schema);

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      return;
    }
    if (value is! Map<dynamic, dynamic>) {
      context.addError(fieldPath, message);
      return;
    }
    final normalized = value is Map<String, dynamic>
        ? value
        : value.map(
            (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
          );
    final result = schema.validate(normalized);
    if (result.isInvalid) {
      context.mergePrefixed(fieldPath, result.errors);
    }
  }
}

final class _ListOfRule implements ListFieldRule, SchemaAwareFieldRule {
  const _ListOfRule(this.elementRules, {required this.message});

  @override
  final List<FieldRule> elementRules;
  final String message;

  @override
  FieldSchemaDescriptor describeSchema() =>
      FieldSchemaDescriptor(type: 'array', elementRules: elementRules);

  @override
  void validate(String fieldPath, Object? value, ValidationContext context) {
    if (value == null) {
      return;
    }
    if (value is! List<dynamic>) {
      context.addError(fieldPath, message);
      return;
    }
    for (var i = 0; i < value.length; i++) {
      final itemPath = '$fieldPath[$i]';
      final item = value[i];
      for (final rule in elementRules) {
        rule.validate(itemPath, item, context);
      }
    }
  }
}
