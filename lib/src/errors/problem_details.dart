import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../http/response.dart';
import '../validation/dto.dart';

/// Error serialization mode used across Zest HTTP responses and middlewares.
enum ErrorFormatMode {
  /// Standard Zest JSON envelope (`statusCode`, `code`, `message`, `details`).
  zestJson,

  /// RFC 9457 Problem Details (`application/problem+json`).
  problemJson,
}

/// RFC 9457 Problem Details representation (`application/problem+json`).
@immutable
class ProblemDetails {
  /// Creates an RFC 9457 [ProblemDetails] payload.
  ProblemDetails({
    this.type = 'about:blank',
    required this.title,
    required this.status,
    this.detail,
    this.instance,
    this.code,
    Map<String, dynamic>? extensions,
  }) : extensions = extensions == null || extensions.isEmpty
            ? null
            : Map<String, dynamic>.unmodifiable(extensions);

  /// Converts a [ZestException] into an RFC 9457 [ProblemDetails].
  ///
  /// When [isProduction] is `true`, server (`5xx`) errors redact internal
  /// diagnostic messages and extension details, and stack-trace/cause keys
  /// are stripped from extensions.
  factory ProblemDetails.fromException(
    ZestException exception, {
    String? type,
    String? title,
    String? instance,
    bool isProduction = false,
  }) {
    final status = exception.statusCode;
    final resolvedType = type ?? _problemTypeForCode(exception.code);
    final resolvedTitle = title ?? _defaultTitleForStatus(status);

    if (isProduction && status >= HttpStatus.internalServerError) {
      return ProblemDetails(
        type: resolvedType,
        title: resolvedTitle,
        status: status,
        detail: 'Internal server error',
        instance: instance,
        code: exception.code,
      );
    }

    final ext = _buildExtensions(exception, isProduction: isProduction);
    return ProblemDetails(
      type: resolvedType,
      title: resolvedTitle,
      status: status,
      detail: exception.message,
      instance: instance,
      code: exception.code,
      extensions: ext,
    );
  }

  /// Standard RFC 9457 content type with UTF-8 charset.
  static const String contentType = 'application/problem+json; charset=utf-8';

  /// Base URI prefix used for Zest exception problem types.
  static const String problemTypePrefix = 'https://zest.dev/problems/';

  static const Set<String> _reservedMembers = <String>{
    'type',
    'title',
    'status',
    'detail',
    'instance',
    'code',
  };

  static const Set<String> _sensitiveKeys = <String>{
    'stacktrace',
    'stack_trace',
    'stack',
    'cause',
    'trace',
  };

  /// URI reference identifying the problem type (defaults to `'about:blank'`).
  final String type;

  /// Short, human-readable summary of the problem type.
  final String title;

  /// HTTP status code generated for this problem occurrence.
  final int status;

  /// Human-readable explanation specific to this occurrence.
  final String? detail;

  /// URI reference identifying the specific occurrence (for example request path).
  final String? instance;

  /// Stable Zest machine-readable error code extension member, if available.
  final String? code;

  /// Optional unmodifiable extension members (such as `errors` on validation).
  final Map<String, dynamic>? extensions;

  /// Serializes this [ProblemDetails] object to an RFC 9457 JSON map.
  Map<String, dynamic> toJson() {
    final payload = <String, dynamic>{
      'type': type,
      'title': title,
      'status': status,
      if (detail != null) 'detail': detail,
      if (instance != null) 'instance': instance,
      if (code != null) 'code': code,
    };

    final ext = extensions;
    if (ext != null) {
      for (final entry in ext.entries) {
        if (!_reservedMembers.contains(entry.key)) {
          payload[entry.key] = entry.value;
        }
      }
    }
    return payload;
  }

  /// Encodes [toJson] as a JSON string.
  String toJsonString() =>
      jsonEncode(toJson(), toEncodable: zestJsonToEncodable);

  static String _problemTypeForCode(String code) {
    final normalized = code
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (normalized.isEmpty) {
      return 'about:blank';
    }
    return '$problemTypePrefix$normalized';
  }

  static String _defaultTitleForStatus(int status) {
    return switch (status) {
      HttpStatus.badRequest => 'Bad Request',
      HttpStatus.unauthorized => 'Unauthorized',
      HttpStatus.forbidden => 'Forbidden',
      HttpStatus.notFound => 'Not Found',
      HttpStatus.methodNotAllowed => 'Method Not Allowed',
      HttpStatus.conflict => 'Conflict',
      HttpStatus.requestEntityTooLarge => 'Payload Too Large',
      HttpStatus.unprocessableEntity => 'Unprocessable Content',
      HttpStatus.upgradeRequired => 'Upgrade Required',
      HttpStatus.tooManyRequests => 'Too Many Requests',
      HttpStatus.internalServerError => 'Internal Server Error',
      HttpStatus.badGateway => 'Bad Gateway',
      HttpStatus.serviceUnavailable => 'Service Unavailable',
      HttpStatus.gatewayTimeout => 'Gateway Timeout',
      _ => 'HTTP $status',
    };
  }

  static Map<String, dynamic>? _buildExtensions(
    ZestException exception, {
    required bool isProduction,
  }) {
    final result = <String, dynamic>{};

    if (exception is ValidationException) {
      result['errors'] = exception.fieldErrors;
    }

    final details = exception.details;
    if (details != null) {
      for (final entry in details.entries) {
        if (exception is ValidationException && entry.key == 'fieldErrors') {
          continue;
        }
        if (isProduction && _sensitiveKeys.contains(entry.key.toLowerCase())) {
          continue;
        }
        result[entry.key] = entry.value;
      }
    }

    return result.isEmpty ? null : result;
  }
}

/// Converts thrown exceptions into [ZestResponse] instances using the configured
/// [ErrorFormatMode] and [isProduction] sanitization policy.
class ZestErrorFormatter {
  /// Creates a [ZestErrorFormatter].
  const ZestErrorFormatter({
    this.mode = ErrorFormatMode.zestJson,
    this.isProduction = false,
  });

  /// Output format mode (`zestJson` or `problemJson`).
  final ErrorFormatMode mode;

  /// Whether server `5xx` internal details and trace metadata are redacted.
  final bool isProduction;

  /// Formats a typed [ZestException] into a [ZestResponse].
  ZestResponse formatException(
    ZestException exception, {
    String? instance,
    Map<String, String>? headers,
  }) {
    final mergedHeaders = _mergeRateLimitHeaders(exception, headers);

    if (mode == ErrorFormatMode.problemJson) {
      final problem = ProblemDetails.fromException(
        exception,
        instance: instance,
        isProduction: isProduction,
      );
      return ZestResponse.problem(problem, headers: mergedHeaders);
    }

    if (isProduction &&
        exception.statusCode >= HttpStatus.internalServerError) {
      final sanitized = ZestException(
        statusCode: exception.statusCode,
        code: exception.code,
        message: 'Internal server error',
      );
      return ZestResponse.fromException(sanitized, headers: mergedHeaders);
    }

    if (isProduction && exception.details != null) {
      final filteredDetails = <String, dynamic>{};
      for (final entry in exception.details!.entries) {
        if (!ProblemDetails._sensitiveKeys.contains(entry.key.toLowerCase())) {
          filteredDetails[entry.key] = entry.value;
        }
      }
      final sanitized = ZestException(
        statusCode: exception.statusCode,
        code: exception.code,
        message: exception.message,
        details: filteredDetails.isEmpty ? null : filteredDetails,
      );
      return ZestResponse.fromException(sanitized, headers: mergedHeaders);
    }

    return ZestResponse.fromException(exception, headers: mergedHeaders);
  }

  /// Formats an unexpected non-[ZestException] error safely without exposing
  /// raw exception messages or stack traces.
  ZestResponse formatUnhandledError({String? instance}) {
    return formatException(InternalServerException(), instance: instance);
  }

  static Map<String, String>? _mergeRateLimitHeaders(
    ZestException exception,
    Map<String, String>? headers,
  ) {
    if (exception is TooManyRequestsException &&
        exception.retryAfterSeconds != null) {
      return <String, String>{
        if (headers != null) ...headers,
        HttpHeaders.retryAfterHeader: '${exception.retryAfterSeconds}',
      };
    }
    return headers;
  }
}
