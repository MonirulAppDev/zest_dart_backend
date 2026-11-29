import 'dart:convert';

import 'package:meta/meta.dart';

/// Base HTTP-aware exception in Zest with a pre-computed JSON payload.
///
/// The [toJson] map is allocated once at construction time as an unmodifiable
/// map, and [toJsonString] caches its UTF-8 JSON encoding on first access to
/// avoid repeated allocations on hot error paths.
@immutable
class ZestException implements Exception {
  /// Creates a [ZestException].
  ZestException({
    required this.statusCode,
    required this.code,
    required this.message,
    Map<String, dynamic>? details,
    this.cause,
  })  : details =
            details == null ? null : Map<String, dynamic>.unmodifiable(details),
        _jsonPayload = Map<String, dynamic>.unmodifiable(<String, dynamic>{
          'statusCode': statusCode,
          'code': code,
          'message': message,
          if (details != null)
            'details': Map<String, dynamic>.unmodifiable(details),
        });

  /// HTTP status code associated with this error (for example `404` or `500`).
  final int statusCode;

  /// Stable, machine-readable error code (for example `'VALIDATION_ERROR'`).
  final String code;

  /// Human-readable message suitable for HTTP error responses.
  final String message;

  /// Optional unmodifiable structured metadata for clients.
  final Map<String, dynamic>? details;

  /// Optional internal cause (intentionally omitted from [toJson]).
  final Object? cause;

  final Map<String, dynamic> _jsonPayload;

  late final String _encodedJson = jsonEncode(_jsonPayload);

  /// Returns the pre-computed, unmodifiable JSON payload for this exception.
  Map<String, dynamic> toJson() => _jsonPayload;

  /// Returns the cached JSON-encoded string representation of [toJson].
  String toJsonString() => _encodedJson;

  @override
  String toString() => '$runtimeType($statusCode, $code): $message';
}

/// Exception representing an HTTP `400 Bad Request` error.
@immutable
class BadRequestException extends ZestException {
  /// Creates a [BadRequestException].
  BadRequestException({
    super.message = 'Bad request',
    super.code = 'BAD_REQUEST',
    super.details,
    super.cause,
  }) : super(statusCode: 400);
}

/// Exception representing an HTTP `401 Unauthorized` error.
@immutable
class UnauthorizedException extends ZestException {
  /// Creates an [UnauthorizedException].
  UnauthorizedException({
    super.message = 'Unauthorized',
    super.code = 'UNAUTHORIZED',
    super.details,
    super.cause,
  }) : super(statusCode: 401);
}

/// Exception representing an HTTP `403 Forbidden` error.
@immutable
class ForbiddenException extends ZestException {
  /// Creates a [ForbiddenException].
  ForbiddenException({
    super.message = 'Forbidden',
    super.code = 'FORBIDDEN',
    super.details,
    super.cause,
  }) : super(statusCode: 403);
}

/// Exception representing an HTTP `404 Not Found` error.
@immutable
class NotFoundException extends ZestException {
  /// Creates a [NotFoundException].
  NotFoundException({
    super.message = 'Resource not found',
    super.code = 'NOT_FOUND',
    super.details,
    super.cause,
  }) : super(statusCode: 404);
}

/// Exception representing an HTTP `409 Conflict` error.
@immutable
class ConflictException extends ZestException {
  /// Creates a [ConflictException].
  ConflictException({
    super.message = 'Conflict',
    super.code = 'CONFLICT',
    super.details,
    super.cause,
  }) : super(statusCode: 409);
}

/// Exception representing an HTTP `422 Unprocessable Entity` validation error
/// with immutable field-level errors.
@immutable
class ValidationException extends ZestException {
  /// Creates a [ValidationException] carrying per-field error lists.
  ValidationException({
    String message = 'Validation failed',
    String code = 'VALIDATION_ERROR',
    Map<String, List<String>> fieldErrors = const <String, List<String>>{},
    Map<String, dynamic>? details,
    Object? cause,
  }) : this._(
          message: message,
          code: code,
          fieldErrors: _freezeFieldErrors(fieldErrors),
          details: details,
          cause: cause,
        );

  /// Creates a [ValidationException] from a single message per field.
  factory ValidationException.fromSingleErrors(
    Map<String, String> fieldErrors, {
    String message = 'Validation failed',
    String code = 'VALIDATION_ERROR',
    Map<String, dynamic>? details,
    Object? cause,
  }) {
    return ValidationException(
      message: message,
      code: code,
      fieldErrors: fieldErrors.map(
        (String field, String error) =>
            MapEntry<String, List<String>>(field, <String>[error]),
      ),
      details: details,
      cause: cause,
    );
  }

  ValidationException._({
    required super.message,
    required super.code,
    required this.fieldErrors,
    Map<String, dynamic>? details,
    super.cause,
  }) : super(
          statusCode: 422,
          details: <String, dynamic>{
            if (details != null) ...details,
            'fieldErrors': fieldErrors,
          },
        );

  /// Unmodifiable map of field names to validation error messages.
  final Map<String, List<String>> fieldErrors;

  static Map<String, List<String>> _freezeFieldErrors(
    Map<String, List<String>> source,
  ) {
    return Map<String, List<String>>.unmodifiable(
      source.map(
        (String field, List<String> messages) => MapEntry<String, List<String>>(
          field,
          List<String>.unmodifiable(messages),
        ),
      ),
    );
  }
}

/// Exception representing an HTTP `429 Too Many Requests` rate-limit error.
@immutable
class TooManyRequestsException extends ZestException {
  /// Creates a [TooManyRequestsException] with an optional [retryAfterSeconds]
  /// delay hint.
  TooManyRequestsException({
    super.message = 'Too many requests',
    super.code = 'TOO_MANY_REQUESTS',
    int? retryAfterSeconds,
    Map<String, dynamic>? details,
    super.cause,
  })  : retryAfterSeconds = _validateRetryAfter(retryAfterSeconds),
        super(
          statusCode: 429,
          details: _buildDetails(retryAfterSeconds, details),
        );

  /// Optional number of seconds after which the client may retry.
  final int? retryAfterSeconds;

  static int? _validateRetryAfter(int? retryAfterSeconds) {
    if (retryAfterSeconds != null) {
      RangeError.checkNotNegative(retryAfterSeconds, 'retryAfterSeconds');
    }
    return retryAfterSeconds;
  }

  static Map<String, dynamic>? _buildDetails(
    int? retryAfterSeconds,
    Map<String, dynamic>? details,
  ) {
    if (retryAfterSeconds == null && details == null) {
      return null;
    }
    return <String, dynamic>{
      if (details != null) ...details,
      if (retryAfterSeconds != null) 'retryAfterSeconds': retryAfterSeconds,
    };
  }
}

/// Exception representing an HTTP `500 Internal Server Error`.
@immutable
class InternalServerException extends ZestException {
  /// Creates an [InternalServerException].
  InternalServerException({
    super.message = 'Internal server error',
    super.code = 'INTERNAL_SERVER_ERROR',
    super.details,
    super.cause,
  }) : super(statusCode: 500);
}
