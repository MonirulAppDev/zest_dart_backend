import 'dart:convert';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('ZestException base payload and caching', () {
    test('pre-computes immutable JSON map and excludes cause and null details',
        () {
      final exception = ZestException(
        statusCode: 503,
        code: 'SERVICE_UNAVAILABLE',
        message: 'Upstream maintenance',
        cause: StateError('socket closed'),
      );

      expect(exception, isA<Exception>());
      expect(
        identical(exception.toJson(), exception.toJson()),
        isTrue,
      );
      expect(
        exception.toJson(),
        equals(<String, dynamic>{
          'statusCode': 503,
          'code': 'SERVICE_UNAVAILABLE',
          'message': 'Upstream maintenance',
        }),
      );
      expect(exception.toJson().containsKey('details'), isFalse);
      expect(exception.toJson().containsKey('cause'), isFalse);
      expect(
        () => exception.toJson()['statusCode'] = 200,
        throwsUnsupportedError,
      );
      expect(
        jsonDecode(exception.toJsonString()),
        equals(exception.toJson()),
      );
      expect(
        exception.toString(),
        equals('ZestException(503, SERVICE_UNAVAILABLE): Upstream maintenance'),
      );
    });

    test('includes immutable details in toJson() when provided', () {
      final exception = NotFoundException(
        message: 'User not found',
        code: 'USER_NOT_FOUND',
        details: <String, dynamic>{'userId': 'usr_42'},
      );

      expect(exception.statusCode, equals(404));
      expect(
        exception.toJson(),
        equals(<String, dynamic>{
          'statusCode': 404,
          'code': 'USER_NOT_FOUND',
          'message': 'User not found',
          'details': <String, dynamic>{'userId': 'usr_42'},
        }),
      );
      expect(
        () => exception.details!['extra'] = true,
        throwsUnsupportedError,
      );
    });
  });

  group('Built-in ZestException subclasses', () {
    test('exposes expected status codes, default codes, and messages', () {
      final badRequest = BadRequestException();
      final unauthorized = UnauthorizedException();
      final forbidden = ForbiddenException();
      final notFound = NotFoundException();
      final conflict = ConflictException();
      final internal = InternalServerException();

      expect(badRequest.statusCode, equals(400));
      expect(badRequest.code, equals('BAD_REQUEST'));
      expect(badRequest.toJson()['statusCode'], equals(400));

      expect(unauthorized.statusCode, equals(401));
      expect(unauthorized.code, equals('UNAUTHORIZED'));

      expect(forbidden.statusCode, equals(403));
      expect(forbidden.code, equals('FORBIDDEN'));

      expect(notFound.statusCode, equals(404));
      expect(notFound.code, equals('NOT_FOUND'));

      expect(conflict.statusCode, equals(409));
      expect(conflict.code, equals('CONFLICT'));

      expect(internal.statusCode, equals(500));
      expect(internal.code, equals('INTERNAL_SERVER_ERROR'));
    });

    test('ValidationException exposes immutable fieldErrors in toJson()', () {
      final exception = ValidationException(
        fieldErrors: <String, List<String>>{
          'email': <String>['Must be a valid email address'],
          'password': <String>['Minimum 8 characters', 'Needs a digit'],
        },
        details: const <String, dynamic>{'form': 'signup'},
      );

      expect(exception.statusCode, equals(422));
      expect(exception.code, equals('VALIDATION_ERROR'));
      expect(
        exception.fieldErrors['password'],
        equals(<String>['Minimum 8 characters', 'Needs a digit']),
      );
      expect(
        exception.toJson(),
        equals(<String, dynamic>{
          'statusCode': 422,
          'code': 'VALIDATION_ERROR',
          'message': 'Validation failed',
          'details': <String, dynamic>{
            'form': 'signup',
            'fieldErrors': <String, List<String>>{
              'email': <String>['Must be a valid email address'],
              'password': <String>['Minimum 8 characters', 'Needs a digit'],
            },
          },
        }),
      );
      expect(
        () => exception.fieldErrors['email']!.add('extra'),
        throwsUnsupportedError,
      );
    });

    test('ValidationException.fromSingleErrors wraps single field messages',
        () {
      final exception = ValidationException.fromSingleErrors(
        const <String, String>{'username': 'Already taken'},
      );

      expect(exception.statusCode, equals(422));
      expect(
        exception.fieldErrors,
        equals(<String, List<String>>{
          'username': <String>['Already taken'],
        }),
      );
    });

    test('TooManyRequestsException handles optional retryAfterSeconds', () {
      final limited = TooManyRequestsException(
        retryAfterSeconds: 45,
        details: const <String, dynamic>{'limit': 100},
      );
      expect(limited.statusCode, equals(429));
      expect(limited.code, equals('TOO_MANY_REQUESTS'));
      expect(limited.retryAfterSeconds, equals(45));
      expect(
        limited.toJson()['details'],
        equals(<String, dynamic>{
          'limit': 100,
          'retryAfterSeconds': 45,
        }),
      );

      final withoutRetry = TooManyRequestsException();
      expect(withoutRetry.retryAfterSeconds, isNull);
      expect(withoutRetry.toJson().containsKey('details'), isFalse);

      expect(
        () => TooManyRequestsException(retryAfterSeconds: -1),
        throwsRangeError,
      );
    });
  });
}
