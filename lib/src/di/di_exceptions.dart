import 'package:meta/meta.dart';

/// Base exception for dependency injection registration and resolution errors.
@immutable
sealed class DiException implements Exception {
  const DiException({
    required this.message,
    required this.type,
    this.name,
  });

  /// Human-readable error message explaining the DI failure.
  final String message;

  /// Target dependency [Type] involved in the failure.
  final Type type;

  /// Optional named qualifier involved in the failure.
  final String? name;

  /// Formats a dependency key ([type] + optional [name]) for diagnostics.
  static String formatKey(Type type, [String? name]) {
    return name == null ? '$type' : '$type(name: "$name")';
  }

  @override
  String toString() => '$runtimeType: $message';
}

/// Thrown when resolving a dependency that has not been registered.
@immutable
final class DependencyNotFoundException extends DiException {
  /// Creates a [DependencyNotFoundException] for [type] and optional [name].
  DependencyNotFoundException({
    required super.type,
    super.name,
  }) : super(
          message: 'No registration found for '
              '${DiException.formatKey(type, name)}.',
        );
}

/// Thrown when a scoped dependency is resolved outside an active [ZestScope],
/// or when resolving from a disposed scope.
@immutable
final class ScopedDependencyException extends DiException {
  /// Creates a [ScopedDependencyException] for [type] and optional [name].
  ScopedDependencyException({
    required super.type,
    super.name,
    String? message,
  }) : super(
          message: message ??
              'Scoped dependency ${DiException.formatKey(type, name)} '
                  'cannot be resolved from the root ZestContainer. '
                  'Create a ZestScope via createScope() first.',
        );
}

/// Thrown when resolving a dependency forms a circular dependency graph.
@immutable
final class CircularDependencyException extends DiException {
  /// Creates a [CircularDependencyException] recording the exact [cycle].
  CircularDependencyException({
    required super.type,
    super.name,
    required List<String> cycle,
  })  : cycle = List<String>.unmodifiable(cycle),
        super(
          message: 'Circular dependency detected: ${cycle.join(' -> ')}.',
        );

  /// Ordered sequence of dependency keys forming the dependency cycle.
  final List<String> cycle;
}
