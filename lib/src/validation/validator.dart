import 'package:meta/meta.dart';

import '../core/exceptions.dart';

/// Accumulated validation result containing all field-level errors collected
/// during a single validation pass.
@immutable
class ValidationResult {
  /// Creates a [ValidationResult] from accumulated [errors].
  ValidationResult(
      [Map<String, List<String>> errors = const <String, List<String>>{}])
      : errors = errors.isEmpty
            ? const <String, List<String>>{}
            : Map<String, List<String>>.unmodifiable(
                errors.map(
                  (String key, List<String> value) =>
                      MapEntry<String, List<String>>(
                    key,
                    List<String>.unmodifiable(value),
                  ),
                ),
              );

  const ValidationResult._empty() : errors = const <String, List<String>>{};

  /// Reusable valid result with zero allocations.
  static const ValidationResult valid = ValidationResult._empty();

  /// Unmodifiable map of field paths to validation error messages.
  final Map<String, List<String>> errors;

  /// Whether validation passed with zero errors.
  bool get isValid => errors.isEmpty;

  /// Whether validation failed with one or more errors.
  bool get isInvalid => errors.isNotEmpty;

  /// Throws a [ValidationException] (`422`) when [isInvalid] is `true`.
  void throwIfInvalid({String message = 'Validation failed'}) {
    if (isInvalid) {
      throw toException(message: message);
    }
  }

  /// Converts this result into a [ValidationException].
  ValidationException toException({String message = 'Validation failed'}) {
    return ValidationException(
      message: message,
      fieldErrors: errors,
    );
  }
}

/// Mutable validation accumulator threaded through [FieldRule] evaluation so
/// nested objects and lists can report errors with dot-notation and bracket
/// paths (e.g. `'address.city'`, `'items[1].price'`).
class ValidationContext {
  /// Creates a [ValidationContext].
  ValidationContext([Map<String, List<String>>? errors])
      : _errors = errors ?? <String, List<String>>{};

  final Map<String, List<String>> _errors;

  /// Records a validation [message] for [path].
  void addError(String path, String message) {
    _errors.putIfAbsent(path, () => <String>[]).add(message);
  }

  /// Merges [nestedErrors] under [prefixPath] using dot/bracket notation.
  void mergePrefixed(
    String prefixPath,
    Map<String, List<String>> nestedErrors,
  ) {
    for (final entry in nestedErrors.entries) {
      final key = entry.key;
      final fullPath = key.isEmpty
          ? prefixPath
          : (key.startsWith('[') ? '$prefixPath$key' : '$prefixPath.$key');
      for (final message in entry.value) {
        addError(fullPath, message);
      }
    }
  }

  /// Whether no errors have been recorded yet.
  bool get isValid => _errors.isEmpty;

  /// Builds an immutable [ValidationResult] snapshot.
  ValidationResult toResult() {
    return _errors.isEmpty ? ValidationResult.valid : ValidationResult(_errors);
  }
}

/// Contract implemented by composable field validation rules.
abstract interface class FieldRule {
  /// Validates [value] at [fieldPath], recording any errors into [context].
  void validate(String fieldPath, Object? value, ValidationContext context);
}

/// Helper for running a list of [FieldRule]s against a field map or single
/// DTO fields without stopping on the first error.
abstract final class ZestValidator {
  /// Validates [rulesByField] against [values] and returns a
  /// [ValidationResult] containing all accumulated field errors.
  static ValidationResult validateFields(
    Map<String, List<FieldRule>> rulesByField,
    Map<String, Object?> values,
  ) {
    final context = ValidationContext();
    for (final entry in rulesByField.entries) {
      final field = entry.key;
      final value = values[field];
      for (final rule in entry.value) {
        rule.validate(field, value, context);
      }
    }
    return context.toResult();
  }
}
