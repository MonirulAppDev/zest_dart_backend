import 'package:meta/meta.dart';

import '../core/config.dart';
import '../di/container.dart';

/// Immutable typed options wrapper mirroring .NET's `IOptions<T>`.
@immutable
class ZestOptions<T extends Object> {
  /// Creates a [ZestOptions] wrapping [value].
  const ZestOptions(this.value);

  /// Bound configuration options object.
  final T value;

  @override
  String toString() => 'ZestOptions<$T>($value)';
}

/// Thrown when fail-fast options validation fails during startup (`boot()`).
@immutable
class OptionsValidationException extends ZestConfigException {
  /// Creates an [OptionsValidationException] capturing [errors] for
  /// [optionsType].
  OptionsValidationException({
    required this.optionsType,
    required List<String> errors,
    super.cause,
  })  : errors = List<String>.unmodifiable(errors),
        super(
          'Options validation failed for $optionsType: ${errors.join('; ')}',
          key: '$optionsType',
        );

  /// Option class [Type] whose validation failed.
  final Type optionsType;

  /// List of validation failure descriptions.
  final List<String> errors;
}

/// Callback binding a strongly-typed options instance [T] from [ZestConfig].
typedef OptionsBinder<T extends Object> = T Function(ZestConfig config);

/// Callback validating a bound options instance [T], returning a list of error
/// descriptions (empty when valid).
typedef OptionsValidator<T extends Object> = List<String> Function(T options);

final class _OptionEntry {
  const _OptionEntry({
    required this.validateOnStart,
    required this.validateInstance,
  });

  final bool validateOnStart;
  final void Function(ZestContainer container) validateInstance;
}

/// Registry tracking typed options bindings and startup validators for
/// fail-fast verification during `Zest.boot()`.
class OptionsRegistry {
  final Map<Type, _OptionEntry> _entries = <Type, _OptionEntry>{};

  /// Registers and binds typed options [T] from [config] into [container]
  /// (registering both `T` and `ZestOptions<T>`).
  void register<T extends Object>({
    required ZestConfig config,
    required ZestContainer container,
    required OptionsBinder<T> binder,
    OptionsValidator<T>? validate,
    bool validateOnStart = true,
  }) {
    container.registerLazySingleton<T>((ZestContainer _) => binder(config));
    container.registerLazySingleton<ZestOptions<T>>(
      (ZestContainer c) => ZestOptions<T>(c.get<T>()),
    );

    _entries[T] = _OptionEntry(
      validateOnStart: validateOnStart,
      validateInstance: (ZestContainer c) {
        final T instance;
        try {
          instance = c.get<T>();
        } on OptionsValidationException {
          rethrow;
        } catch (error) {
          throw OptionsValidationException(
            optionsType: T,
            errors: <String>['$error'],
            cause: error,
          );
        }

        if (validate == null) {
          return;
        }
        final errors = validate(instance);
        if (errors.isNotEmpty) {
          throw OptionsValidationException(
            optionsType: T,
            errors: errors,
          );
        }
      },
    );
  }

  /// Resolves the bound options instance [T] from [container].
  T getOptions<T extends Object>(ZestContainer container) =>
      container.getOptions<T>();

  /// Validates all options registered with `validateOnStart: true`, throwing
  /// [OptionsValidationException] immediately if any binding or check fails.
  void validateStartup(ZestContainer container) {
    for (final entry in _entries.values) {
      if (entry.validateOnStart) {
        entry.validateInstance(container);
      }
    }
  }

  /// Validates every registered option entry regardless of `validateOnStart`.
  void validateAll(ZestContainer container) {
    for (final entry in _entries.values) {
      entry.validateInstance(container);
    }
  }
}

/// Convenience typed options accessor on [ZestContainer].
extension ZestContainerOptionsExtension on ZestContainer {
  /// Resolves the strongly-typed options instance [T] bound via
  /// `configureOptions<T>()`.
  T getOptions<T extends Object>() {
    final wrapped = tryGet<ZestOptions<T>>();
    if (wrapped != null) {
      return wrapped.value;
    }
    return get<T>();
  }
}
