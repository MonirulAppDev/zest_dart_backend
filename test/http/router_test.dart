import 'package:test/test.dart';
import 'package:zest/zest.dart';

ZestHandler _tag(String label) {
  return (ZestRequest req) => ZestResponse.text(label);
}

void main() {
  group('ZestRouter static, param, wildcard, and trailing slashes', () {
    test('matches static routes with compressed radix splitting', () {
      final router = ZestRouter()
        ..get('/', _tag('root'))
        ..get('/api/v1/users/profile', _tag('profile'))
        ..get('/api/v1/users/settings', _tag('settings'))
        ..get('/api/v1/users', _tag('users'))
        ..get('/api/v1/posts', _tag('posts'));

      expect(
        (router.match('GET', '/') as RouteMatched).handler,
        isNotNull,
      );

      final profile = router.match('GET', '/api/v1/users/profile');
      expect(profile, isA<RouteMatched>());

      final settings = router.match('GET', '/api/v1/users/settings');
      expect(settings, isA<RouteMatched>());

      final usersTrailing = router.match('GET', '/api/v1/users/');
      expect(usersTrailing, isA<RouteMatched>());

      final duplicateSlashes = router.match('GET', '//api//v1/posts/');
      expect(duplicateSlashes, isA<RouteMatched>());
    });

    test('extracts :param segments and handles static fallback to :param', () {
      final router = ZestRouter()
        ..get('/users/me/settings', _tag('me_settings'))
        ..get('/users/profile', _tag('static_profile'))
        ..get('/users/:id', _tag('user_by_id'))
        ..get('/users/:id/posts/:postId', _tag('user_post'));

      final exactStatic = router.match('GET', '/users/profile');
      expect(exactStatic, isA<RouteMatched>());
      expect((exactStatic as RouteMatched).params, isEmpty);

      // Partial static prefix 'me' must fall back to :id!
      final partialFallback = router.match('GET', '/users/me');
      expect(partialFallback, isA<RouteMatched>());
      expect(
        (partialFallback as RouteMatched).params,
        equals(<String, String>{'id': 'me'}),
      );

      // Partial match 'prof' against 'profile' must fall back to :id!
      final partialWord = router.match('GET', '/users/prof');
      expect(partialWord, isA<RouteMatched>());
      expect(
        (partialWord as RouteMatched).params,
        equals(<String, String>{'id': 'prof'}),
      );

      final multiParam = router.match('GET', '/users/42/posts/abc/');
      expect(multiParam, isA<RouteMatched>());
      expect(
        (multiParam as RouteMatched).params,
        equals(<String, String>{'id': '42', 'postId': 'abc'}),
      );

      // Percent-encoded slash inside single parameter stays one parameter.
      final encoded = router.match('GET', '/users/john%20doe%2F1');
      expect(encoded, isA<RouteMatched>());
      expect(
        (encoded as RouteMatched).params,
        equals(<String, String>{'id': 'john doe/1'}),
      );
    });

    test('captures *wildcard catch-all parameters cleanly', () {
      final router = ZestRouter()
        ..get('/files', _tag('files_index'))
        ..get('/files/*filepath', _tag('files_catchall'));

      final index = router.match('GET', '/files');
      expect(index, isA<RouteMatched>());
      expect((index as RouteMatched).params, isEmpty);

      final single = router.match('GET', '/files/readme.md');
      expect(single, isA<RouteMatched>());
      expect(
        (single as RouteMatched).params,
        equals(<String, String>{'filepath': 'readme.md'}),
      );

      final nested = router.match('GET', '/files/assets/my%20img/logo.png');
      expect(nested, isA<RouteMatched>());
      expect(
        (nested as RouteMatched).params,
        equals(<String, String>{'filepath': 'assets/my img/logo.png'}),
      );
    });
  });

  group('ZestRouter HTTP methods, groups, 404 vs 405', () {
    test('supports all HTTP verbs and nested route groups', () {
      final router = ZestRouter();

      router.group('/api', (ZestRouteGroup api) {
        api.group('/v1', (ZestRouteGroup v1) {
          v1
            ..get('/items', _tag('get'))
            ..post('/items', _tag('post'))
            ..put('/items/:id', _tag('put'))
            ..patch('/items/:id', _tag('patch'))
            ..delete('/items/:id', _tag('delete'))
            ..head('/items', _tag('head'))
            ..options('/items', _tag('options'))
            ..any('/health', _tag('any'));
        });
      });

      expect(router.match('GET', '/api/v1/items'), isA<RouteMatched>());
      expect(router.match('POST', '/api/v1/items'), isA<RouteMatched>());
      expect(router.match('PUT', '/api/v1/items/9'), isA<RouteMatched>());
      expect(router.match('PATCH', '/api/v1/items/9'), isA<RouteMatched>());
      expect(router.match('DELETE', '/api/v1/items/9'), isA<RouteMatched>());
      expect(router.match('HEAD', '/api/v1/items'), isA<RouteMatched>());
      expect(router.match('OPTIONS', '/api/v1/items'), isA<RouteMatched>());
      expect(router.match('TRACE', '/api/v1/health'), isA<RouteMatched>());
    });

    test('distinguishes 404 NotFound from 405 MethodNotAllowed with Allow list',
        () {
      final router = ZestRouter()
        ..get('/users/:id', _tag('get_user'))
        ..delete('/users/:id', _tag('delete_user'))
        ..get('/files/*path', _tag('get_file'));

      expect(router.match('GET', '/unknown/path'), isA<RouteNotFound>());

      final wrongMethod = router.match('POST', '/users/123');
      expect(wrongMethod, isA<RouteMethodNotAllowed>());
      expect(
        (wrongMethod as RouteMethodNotAllowed).allowedMethods,
        equals(<String>['DELETE', 'GET']),
      );

      final wildcardWrongMethod = router.match('PUT', '/files/docs/a.pdf');
      expect(wildcardWrongMethod, isA<RouteMethodNotAllowed>());
      expect(
        (wildcardWrongMethod as RouteMethodNotAllowed).allowedMethods,
        equals(<String>['GET']),
      );
    });

    test('validates malformed route patterns', () {
      final router = ZestRouter();

      expect(
        () => router.get('/users/:id/posts/:id', _tag('dup')),
        throwsArgumentError,
      );
      expect(
        () => router.get('/files/*path/extra', _tag('bad_wildcard')),
        throwsArgumentError,
      );
      expect(
        () => router.get('/users/:', _tag('empty_param')),
        throwsArgumentError,
      );
      expect(
        () => router
          ..get('/users/:id', _tag('a'))
          ..post('/users/:userId', _tag('b')),
        throwsArgumentError,
      );
    });
  });
}
