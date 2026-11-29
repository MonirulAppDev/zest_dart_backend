import 'rules.dart';
import 'validator.dart';

/// Declarative, zero-reflection schema validator for JSON maps and query
/// parameters.
class ZestSchema {
  /// Creates a [ZestSchema] mapping field names to their [FieldRule] lists.
  ///
  /// When [stripUnknownFields] is `true` (the default), [validateOrThrow] and
  /// [sanitize] return a new map containing only keys defined in [fields].
  /// Set [rejectUnknownFields] to `true` to treat extra keys as validation
  /// errors.
  ZestSchema(
    Map<String, List<FieldRule>> fields, {
    this.stripUnknownFields = true,
    this.rejectUnknownFields = false,
  }) : fields = Map<String, List<FieldRule>>.unmodifiable(
          fields.map(
            (String key, List<FieldRule> rules) =>
                MapEntry<String, List<FieldRule>>(
              key,
              List<FieldRule>.unmodifiable(rules),
            ),
          ),
        );

  /// Field rule definitions keyed by JSON/query field name.
  final Map<String, List<FieldRule>> fields;

  /// Whether [sanitize] / [validateOrThrow] drops keys not declared in
  /// [fields].
  final bool stripUnknownFields;

  /// Whether [validate] emits validation errors for undeclared keys.
  final bool rejectUnknownFields;

  /// Returns `true` if [fieldName] includes a [ListFieldRule] (used by query
  /// parameter coercion).
  bool expectsList(String fieldName) {
    final rules = fields[fieldName];
    if (rules == null) {
      return false;
    }
    return rules.any((FieldRule rule) => rule is ListFieldRule);
  }

  /// Returns `true` if [fieldName] expects scalar string values (preventing
  /// unwanted int/bool query coercion for strings like postal codes or IDs).
  bool expectsString(String fieldName) {
    final rules = fields[fieldName];
    if (rules == null) {
      return false;
    }
    return rules.any(
      (FieldRule rule) => rule is StringFieldRule && rule is! ListFieldRule,
    );
  }

  /// Validates [data] against all declared [fields] without stopping on the
  /// first failure.
  ValidationResult validate(Map<String, dynamic> data) {
    final context = ValidationContext();

    if (rejectUnknownFields) {
      for (final key in data.keys) {
        if (!fields.containsKey(key)) {
          context.addError(key, 'Unknown field is not allowed.');
        }
      }
    }

    for (final entry in fields.entries) {
      final field = entry.key;
      final value = data[field];
      for (final rule in entry.value) {
        rule.validate(field, value, context);
      }
    }

    return context.toResult();
  }

  /// Validates [data], throwing `ValidationException` (`422`) on any errors,
  /// and returns a sanitized copy of [data].
  Map<String, dynamic> validateOrThrow(
    Map<String, dynamic> data, {
    String message = 'Validation failed',
  }) {
    validate(data).throwIfInvalid(message: message);
    return sanitize(data);
  }

  /// Returns a clean copy of [data], stripping undeclared keys (including in
  /// nested schemas) when [stripUnknownFields] is `true`.
  Map<String, dynamic> sanitize(Map<String, dynamic> data) {
    if (!stripUnknownFields) {
      return Map<String, dynamic>.of(data);
    }
    final sanitized = <String, dynamic>{};
    for (final entry in fields.entries) {
      final key = entry.key;
      if (!data.containsKey(key)) {
        continue;
      }
      sanitized[key] = _sanitizeValue(data[key], entry.value);
    }
    return sanitized;
  }

  static Object? _sanitizeValue(Object? value, List<FieldRule> rules) {
    if (value == null) {
      return null;
    }
    for (final rule in rules) {
      if (rule is NestedSchemaRule && value is Map<dynamic, dynamic>) {
        final normalized = value is Map<String, dynamic>
            ? value
            : value.map(
                (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
              );
        return rule.schema.sanitize(normalized);
      }
      if (rule is ListFieldRule && value is List<dynamic>) {
        final elementRules = rule.elementRules;
        if (elementRules.any((FieldRule r) => r is NestedSchemaRule)) {
          return value
              .map((dynamic item) => _sanitizeValue(item, elementRules))
              .toList();
        }
      }
    }
    return value;
  }
}
