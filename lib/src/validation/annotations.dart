import 'package:meta/meta.dart';

/// Marks a class as a Zest DTO for lightweight code generation of `fromJson`,
/// `toJson`, `validate()`, `ZestSchema`, and `ZestCodecRegistry` helpers.
@immutable
class ZestDto {
  /// Creates a `@ZestDto()` annotation.
  const ZestDto({
    this.generateSchema = true,
  });

  /// Whether code generation should emit a companion `ZestSchema`.
  final bool generateSchema;
}

/// Base class for validation rule metadata annotations.
@immutable
abstract class ValidationAnnotation {
  /// Creates a [ValidationAnnotation].
  const ValidationAnnotation({this.message});

  /// Optional custom error message overriding the default rule message.
  final String? message;
}

/// Marks a DTO field as required (non-null and non-blank for strings).
@immutable
class Required extends ValidationAnnotation {
  /// Creates a `@Required()` annotation.
  const Required({super.message, this.allowBlank = false});

  /// Whether whitespace-only strings are allowed.
  final bool allowBlank;
}

/// Requires a string/collection/map field to have length `>= min`.
@immutable
class MinLength extends ValidationAnnotation {
  /// Creates a `@MinLength(min)` annotation.
  const MinLength(this.min, {super.message});

  /// Minimum permitted length.
  final int min;
}

/// Requires a string/collection/map field to have length `<= max`.
@immutable
class MaxLength extends ValidationAnnotation {
  /// Creates a `@MaxLength(max)` annotation.
  const MaxLength(this.max, {super.message});

  /// Maximum permitted length.
  final int max;
}

/// Requires a numeric field to be `>= min`.
@immutable
class Min extends ValidationAnnotation {
  /// Creates a `@Min(min)` annotation.
  const Min(this.min, {super.message});

  /// Minimum permitted numeric value.
  final num min;
}

/// Requires a numeric field to be `<= max`.
@immutable
class Max extends ValidationAnnotation {
  /// Creates a `@Max(max)` annotation.
  const Max(this.max, {super.message});

  /// Maximum permitted numeric value.
  final num max;
}

/// Requires a string field to be a valid email address.
@immutable
class Email extends ValidationAnnotation {
  /// Creates a `@Email()` annotation.
  const Email({super.message});
}

/// Requires a string field to be a valid HTTP/HTTPS URL.
@immutable
class Url extends ValidationAnnotation {
  /// Creates a `@Url()` annotation.
  const Url({super.message});
}

/// Requires a string field to match canonical UUID format.
@immutable
class Uuid extends ValidationAnnotation {
  /// Creates a `@Uuid()` annotation.
  const Uuid({super.message});
}

/// Requires a string field to match regular expression [pattern].
@immutable
class Pattern extends ValidationAnnotation {
  /// Creates a `@Pattern(pattern)` annotation.
  const Pattern(this.pattern, {super.message});

  /// Regular expression source string.
  final String pattern;
}

/// Requires a field value to be one of [values].
@immutable
class OneOf extends ValidationAnnotation {
  /// Creates a `@OneOf(values)` annotation.
  const OneOf(this.values, {super.message});

  /// Allowed constant values.
  final List<Object?> values;
}

/// Customizes JSON serialization key mapping and defaults for a DTO field.
@immutable
class JsonKey {
  /// Creates a `@JsonKey()` annotation.
  const JsonKey({
    this.name,
    this.ignore = false,
    this.defaultValue,
  });

  /// JSON property name overriding the Dart field identifier.
  final String? name;

  /// Whether this field is excluded from `fromJson` and `toJson`.
  final bool ignore;

  /// Optional constant fallback value used during deserialization.
  final Object? defaultValue;
}
