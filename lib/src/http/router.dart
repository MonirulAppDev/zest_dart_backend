import 'dart:async';

import '../middleware/middleware.dart';
import '../openapi/openapi_types.dart';
import '../validation/schema.dart';
import 'request.dart';
import 'response.dart';

/// Request handler signature for Zest HTTP routes.
typedef ZestHandler = FutureOr<ZestResponse> Function(ZestRequest request);

/// Canonical wildcard method identifier matching any HTTP verb.
const String _anyMethod = 'ANY';
const int _slashCodeUnit = 47; // '/'

/// Result returned by [ZestRouter.match].
sealed class RouteLookupResult {
  const RouteLookupResult();
}

/// Successful route match containing the target [handler] and extracted path
/// [params].
final class RouteMatched extends RouteLookupResult {
  /// Creates a [RouteMatched] result.
  const RouteMatched({
    required this.handler,
    required this.params,
    this.routePattern,
  });

  /// Matched route handler.
  final ZestHandler handler;

  /// Extracted `:param` and `*wildcard` path parameter values.
  final Map<String, String> params;

  /// Matched normalized route pattern (for example `'/users/:id'`), if any.
  final String? routePattern;
}

/// Indicates the requested path matched one or more routes in the router, but
/// not for the requested HTTP method (`405 Method Not Allowed`).
final class RouteMethodNotAllowed extends RouteLookupResult {
  /// Creates a [RouteMethodNotAllowed] listing sorted [allowedMethods].
  const RouteMethodNotAllowed(this.allowedMethods);

  /// Sorted list of HTTP methods permitted for the matched path.
  final List<String> allowedMethods;
}

/// Indicates no route matched the requested path (`404 Not Found`).
final class RouteNotFound extends RouteLookupResult {
  /// Creates a [RouteNotFound] result.
  const RouteNotFound();
}

/// Shared fluent route registration mixin implemented by [ZestRouter] and
/// [ZestRouteGroup].
abstract mixin class ZestRouteRegistrar {
  /// Registers a route for HTTP [method] and [path] pattern with optional
  /// route-level [middlewares] and OpenAPI metadata.
  void addRoute(
    String method,
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  });

  /// Registers an HTTP `GET` route.
  void get(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'GET',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `POST` route.
  void post(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'POST',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `PUT` route.
  void put(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'PUT',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `PATCH` route.
  void patch(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'PATCH',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `DELETE` route.
  void delete(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'DELETE',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `HEAD` route.
  void head(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'HEAD',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers an HTTP `OPTIONS` route.
  void options(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        'OPTIONS',
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Registers a catch-all method route matching any HTTP method.
  void any(
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) =>
      addRoute(
        _anyMethod,
        path,
        handler,
        middlewares: middlewares,
        operationId: operationId,
        summary: summary,
        description: description,
        tags: tags,
        requestSchema: requestSchema,
        querySchema: querySchema,
        responseSchema: responseSchema,
        requestSchemaName: requestSchemaName,
        responseSchemaName: responseSchemaName,
        requiresAuth: requiresAuth,
        roles: roles,
        successStatusCode: successStatusCode,
        excludeFromOpenApi: excludeFromOpenApi,
      );

  /// Creates a nested route group mounted under [prefix] with optional default
  /// [tags], [requiresAuth], and [roles] inherited by child routes.
  void group(
    String prefix,
    void Function(ZestRouteGroup group) configure, {
    List<String> tags = const <String>[],
    bool? requiresAuth,
    List<String> roles = const <String>[],
  });
}

/// Scoped route group sharing a common URL [prefix] and group-level
/// middlewares and OpenAPI defaults.
final class ZestRouteGroup with ZestRouteRegistrar {
  ZestRouteGroup._(
    this._router,
    this.prefix, {
    List<ZestMiddleware>? middlewares,
    List<String>? tags,
    bool? requiresAuth,
    List<String>? roles,
  })  : _middlewares = middlewares ?? <ZestMiddleware>[],
        _tags = tags ?? const <String>[],
        _requiresAuth = requiresAuth,
        _roles = roles ?? const <String>[];

  final ZestRouter _router;
  final List<ZestMiddleware> _middlewares;
  final List<String> _tags;
  final bool? _requiresAuth;
  final List<String> _roles;

  /// Normalized path prefix applied to all routes inside this group.
  final String prefix;

  /// Attaches a [middleware] to all routes subsequently registered in this
  /// group and its nested child groups.
  void use(ZestMiddleware middleware) {
    _middlewares.add(middleware);
  }

  @override
  void addRoute(
    String method,
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) {
    final effectiveMiddlewares = _middlewares.isEmpty
        ? middlewares
        : middlewares.isEmpty
            ? List<ZestMiddleware>.of(_middlewares)
            : <ZestMiddleware>[..._middlewares, ...middlewares];

    final mergedTags = _mergeUnique(_tags, tags);
    final mergedRoles = _mergeUnique(_roles, roles);
    final effectiveAuth =
        requiresAuth ?? _requiresAuth ?? (mergedRoles.isNotEmpty ? true : null);

    _router.addRoute(
      method,
      _joinPaths(prefix, path),
      handler,
      middlewares: effectiveMiddlewares,
      operationId: operationId,
      summary: summary,
      description: description,
      tags: mergedTags,
      requestSchema: requestSchema,
      querySchema: querySchema,
      responseSchema: responseSchema,
      requestSchemaName: requestSchemaName,
      responseSchemaName: responseSchemaName,
      requiresAuth: effectiveAuth,
      roles: mergedRoles,
      successStatusCode: successStatusCode,
      excludeFromOpenApi: excludeFromOpenApi,
    );
  }

  @override
  void group(
    String prefix,
    void Function(ZestRouteGroup group) configure, {
    List<String> tags = const <String>[],
    bool? requiresAuth,
    List<String> roles = const <String>[],
  }) {
    final mergedRoles = _mergeUnique(_roles, roles);
    final child = ZestRouteGroup._(
      _router,
      _joinPaths(this.prefix, prefix),
      middlewares: List<ZestMiddleware>.of(_middlewares),
      tags: _mergeUnique(_tags, tags),
      requiresAuth: requiresAuth ?? _requiresAuth,
      roles: mergedRoles,
    );
    configure(child);
  }

  static List<String> _mergeUnique(List<String> first, List<String> second) {
    if (first.isEmpty && second.isEmpty) {
      return const <String>[];
    }
    final seen = <String>{};
    final result = <String>[];
    for (final item in first) {
      if (seen.add(item)) {
        result.add(item);
      }
    }
    for (final item in second) {
      if (seen.add(item)) {
        result.add(item);
      }
    }
    return result;
  }
}

/// High-speed compressed Radix-Tree (prefix tree) HTTP router with `O(k)` path
/// lookup where `k` is the path length.
class ZestRouter with ZestRouteRegistrar {
  final _RadixNode _root = _RadixNode();
  final List<ZestMiddleware> _globalMiddlewares = <ZestMiddleware>[];
  final List<OpenApiRouteMeta> _routes = <OpenApiRouteMeta>[];
  final List<
      ({
        String method,
        String path,
        String? routeName,
        int middlewareCount,
        bool requiresAuth,
        List<String> roles,
        bool excludeFromOpenApi,
      })> _registeredRoutes = <({
    String method,
    String path,
    String? routeName,
    int middlewareCount,
    bool requiresAuth,
    List<String> roles,
    bool excludeFromOpenApi,
  })>[];
  int _middlewareVersion = 0;

  /// Unmodifiable list of registered route metadata entries in declaration
  /// order (for OpenAPI / SDK generation).
  List<OpenApiRouteMeta> get routes =>
      List<OpenApiRouteMeta>.unmodifiable(_routes);

  /// Complete list of registered routes (including OpenAPI-excluded system
  /// endpoints) exposed for runtime diagnostics.
  List<
      ({
        String method,
        String path,
        String? routeName,
        int middlewareCount,
        bool requiresAuth,
        List<String> roles,
        bool excludeFromOpenApi,
      })> get registeredRouteRecords => List.unmodifiable(_registeredRoutes);

  /// Unmodifiable view of global middlewares registered on this router.
  List<ZestMiddleware> get globalMiddlewares =>
      List<ZestMiddleware>.unmodifiable(_globalMiddlewares);

  /// Monotonic counter incremented whenever [use] registers a global
  /// middleware, allowing servers to cache pre-composed pipelines safely.
  int get middlewareVersion => _middlewareVersion;

  /// Attaches a global [middleware] executed before route dispatch on every
  /// incoming request.
  void use(ZestMiddleware middleware) {
    _globalMiddlewares.add(middleware);
    _middlewareVersion++;
  }

  /// Composes [globalMiddlewares] around [dispatch].
  ZestHandler composeGlobal(ZestHandler dispatch) {
    return composeMiddlewarePipeline(_globalMiddlewares, dispatch);
  }

  @override
  void addRoute(
    String method,
    String path,
    ZestHandler handler, {
    List<ZestMiddleware> middlewares = const <ZestMiddleware>[],
    String? operationId,
    String? summary,
    String? description,
    List<String> tags = const <String>[],
    Object? requestSchema,
    ZestSchema? querySchema,
    Object? responseSchema,
    String? requestSchemaName,
    String? responseSchemaName,
    bool? requiresAuth,
    List<String> roles = const <String>[],
    int? successStatusCode,
    bool excludeFromOpenApi = false,
  }) {
    final normalizedMethod = method.trim().toUpperCase();
    if (normalizedMethod.isEmpty) {
      throw ArgumentError.value(
          method, 'method', 'HTTP method cannot be empty.');
    }
    final normalizedPath = normalizePath(path);
    final meta = OpenApiRouteMeta(
      method: normalizedMethod,
      path: normalizedPath,
      operationId: operationId,
      summary: summary,
      description: description,
      tags: tags,
      requestSchema: requestSchema,
      querySchema: querySchema,
      responseSchema: responseSchema,
      requestSchemaName: requestSchemaName,
      responseSchemaName: responseSchemaName,
      requiresAuth: requiresAuth,
      roles: roles,
      successStatusCode: successStatusCode,
      excludeFromOpenApi: excludeFromOpenApi,
    );

    final tokens = _parsePattern(path);
    var current = _root;

    for (final token in tokens) {
      switch (token) {
        case _StaticToken(:final text):
          current = _insertStatic(current, text);
        case _ParamToken(:final name):
          final existing = current.paramChild;
          if (existing != null) {
            if (existing.name != name) {
              throw ArgumentError(
                'Conflicting path parameter names ":${existing.name}" and '
                '":$name" at the same position in "$path".',
              );
            }
            current = existing.node;
          } else {
            final edge = _ParamEdge(name, _RadixNode());
            current.paramChild = edge;
            current = edge.node;
          }
        case _WildcardToken(:final name):
          final existing = current.wildcardChild;
          if (existing != null) {
            if (existing.name != name) {
              throw ArgumentError(
                'Conflicting wildcard parameter names "*${existing.name}" and '
                '"*$name" at the same position in "$path".',
              );
            }
            current = existing.node;
          } else {
            final edge = _WildcardEdge(name, _RadixNode());
            current.wildcardChild = edge;
            current = edge.node;
          }
      }
    }

    current.handlers[normalizedMethod] =
        composeMiddlewarePipeline(middlewares, handler);
    current.routePatterns[normalizedMethod] = normalizedPath;

    _routes.removeWhere(
      (OpenApiRouteMeta existing) =>
          existing.method == normalizedMethod &&
          existing.path == normalizedPath,
    );
    if (!excludeFromOpenApi) {
      _routes.add(meta);
    }

    _registeredRoutes.removeWhere(
      (existing) =>
          existing.method == normalizedMethod &&
          existing.path == normalizedPath,
    );
    _registeredRoutes.add((
      method: normalizedMethod,
      path: normalizedPath,
      routeName: operationId,
      middlewareCount: middlewares.length,
      requiresAuth: meta.requiresAuth,
      roles: meta.roles,
      excludeFromOpenApi: excludeFromOpenApi,
    ));
  }

  @override
  void group(
    String prefix,
    void Function(ZestRouteGroup group) configure, {
    List<String> tags = const <String>[],
    bool? requiresAuth,
    List<String> roles = const <String>[],
  }) {
    final routeGroup = ZestRouteGroup._(
      this,
      normalizePath(prefix),
      tags: List<String>.of(tags),
      requiresAuth: requiresAuth,
      roles: List<String>.of(roles),
    );
    configure(routeGroup);
  }

  /// Looks up [method] and [path] in the radix tree.
  ///
  /// Returns [RouteMatched] if found, [RouteMethodNotAllowed] if the path
  /// exists only for other methods, or [RouteNotFound] if no route matches.
  RouteLookupResult match(String method, String path) {
    final normalizedMethod = method.trim().toUpperCase();
    final normalizedPath = normalizePath(path);

    Map<String, String>? params;
    Set<String>? allowedMethods;

    ZestHandler? matchedHandler;
    String? matchedPattern;

    bool search(_RadixNode node, int offset) {
      if (offset == normalizedPath.length) {
        final handler =
            node.handlers[normalizedMethod] ?? node.handlers[_anyMethod];
        if (handler != null) {
          matchedHandler = handler;
          matchedPattern = node.routePatterns[normalizedMethod] ??
              node.routePatterns[_anyMethod];
          return true;
        }
        if (node.handlers.isNotEmpty) {
          (allowedMethods ??= <String>{}).addAll(node.handlers.keys);
        }
        return false;
      }

      // 1. Static prefix child (O(1) first-code-unit lookup).
      final staticChild =
          node.staticChildren[normalizedPath.codeUnitAt(offset)];
      if (staticChild != null &&
          normalizedPath.startsWith(staticChild.prefix, offset)) {
        if (search(staticChild, offset + staticChild.prefix.length)) {
          return true;
        }
      }

      // 2. Named :param child (single segment up to next '/').
      final paramEdge = node.paramChild;
      if (paramEdge != null &&
          normalizedPath.codeUnitAt(offset) != _slashCodeUnit) {
        var end = offset;
        while (end < normalizedPath.length &&
            normalizedPath.codeUnitAt(end) != _slashCodeUnit) {
          end++;
        }
        if (search(paramEdge.node, end)) {
          (params ??= <String, String>{})[paramEdge.name] =
              _decodeSegment(normalizedPath.substring(offset, end));
          return true;
        }
      }

      // 3. Wildcard *catchAll child (captures rest of path).
      final wildcardEdge = node.wildcardChild;
      if (wildcardEdge != null) {
        final handlers = wildcardEdge.node.handlers;
        final handler = handlers[normalizedMethod] ?? handlers[_anyMethod];
        if (handler != null) {
          matchedHandler = handler;
          matchedPattern = wildcardEdge.node.routePatterns[normalizedMethod] ??
              wildcardEdge.node.routePatterns[_anyMethod];
          (params ??= <String, String>{})[wildcardEdge.name] =
              _decodeWildcard(normalizedPath.substring(offset));
          return true;
        }
        if (handlers.isNotEmpty) {
          (allowedMethods ??= <String>{}).addAll(handlers.keys);
        }
      }

      return false;
    }

    if (search(_root, 0) && matchedHandler != null) {
      return RouteMatched(
        handler: matchedHandler!,
        params: params == null
            ? const <String, String>{}
            : Map<String, String>.unmodifiable(params!),
        routePattern: matchedPattern,
      );
    }

    if (allowedMethods != null && allowedMethods!.isNotEmpty) {
      final sorted = allowedMethods!.toList()..sort();
      return RouteMethodNotAllowed(List<String>.unmodifiable(sorted));
    }

    return const RouteNotFound();
  }

  /// Normalizes a URL path by collapsing duplicate slashes, ensuring a leading
  /// `/`, and stripping trailing slashes (except for root `/`).
  static String normalizePath(String path) {
    if (path.isEmpty || path == '/') {
      return '/';
    }

    // Fast path for already-normalized paths (zero allocations).
    if (path.codeUnitAt(0) == _slashCodeUnit &&
        path.codeUnitAt(path.length - 1) != _slashCodeUnit &&
        !path.contains('//')) {
      return path;
    }

    final buffer = StringBuffer();
    var previousWasSlash = false;

    if (path.codeUnitAt(0) != _slashCodeUnit) {
      buffer.writeCharCode(_slashCodeUnit);
      previousWasSlash = true;
    }

    for (var i = 0; i < path.length; i++) {
      final code = path.codeUnitAt(i);
      if (code == _slashCodeUnit) {
        if (!previousWasSlash) {
          buffer.writeCharCode(_slashCodeUnit);
          previousWasSlash = true;
        }
      } else {
        buffer.writeCharCode(code);
        previousWasSlash = false;
      }
    }

    var result = buffer.toString();
    if (result.length > 1 &&
        result.codeUnitAt(result.length - 1) == _slashCodeUnit) {
      result = result.substring(0, result.length - 1);
    }
    return result.isEmpty ? '/' : result;
  }

  static _RadixNode _insertStatic(_RadixNode node, String text) {
    var current = node;
    var remaining = text;

    while (remaining.isNotEmpty) {
      final firstChar = remaining.codeUnitAt(0);
      final existing = current.staticChildren[firstChar];
      if (existing == null) {
        final child = _RadixNode(prefix: remaining);
        current.staticChildren[firstChar] = child;
        return child;
      }

      final lcp = _commonPrefixLength(existing.prefix, remaining);
      if (lcp == existing.prefix.length) {
        if (lcp == remaining.length) {
          return existing;
        }
        current = existing;
        remaining = remaining.substring(lcp);
        continue;
      }

      // Split existing edge at common prefix length.
      final splitNode = _RadixNode(prefix: existing.prefix.substring(0, lcp));
      current.staticChildren[firstChar] = splitNode;

      existing.prefix = existing.prefix.substring(lcp);
      splitNode.staticChildren[existing.prefix.codeUnitAt(0)] = existing;

      if (lcp == remaining.length) {
        return splitNode;
      }

      final newChild = _RadixNode(prefix: remaining.substring(lcp));
      splitNode.staticChildren[newChild.prefix.codeUnitAt(0)] = newChild;
      return newChild;
    }

    return current;
  }

  static int _commonPrefixLength(String a, String b) {
    final max = a.length < b.length ? a.length : b.length;
    var i = 0;
    while (i < max && a.codeUnitAt(i) == b.codeUnitAt(i)) {
      i++;
    }
    return i;
  }

  static List<_PatternToken> _parsePattern(String rawPattern) {
    final normalized = normalizePath(rawPattern);
    final tokens = <_PatternToken>[];
    final seenParams = <String>{};
    final staticBuffer = StringBuffer();

    var i = 0;
    while (i < normalized.length) {
      final ch = normalized[i];
      if (ch == ':' || ch == '*') {
        if (i == 0 || normalized.codeUnitAt(i - 1) != _slashCodeUnit) {
          throw ArgumentError(
            'Parameter "$ch..." must follow "/" in route "$rawPattern".',
          );
        }
        if (staticBuffer.isNotEmpty) {
          tokens.add(_StaticToken(staticBuffer.toString()));
          staticBuffer.clear();
        }

        if (ch == ':') {
          i++;
          final nameStart = i;
          while (i < normalized.length &&
              normalized.codeUnitAt(i) != _slashCodeUnit) {
            i++;
          }
          final name = normalized.substring(nameStart, i);
          if (name.isEmpty) {
            throw ArgumentError(
              'Empty path parameter name in route "$rawPattern".',
            );
          }
          if (!seenParams.add(name)) {
            throw ArgumentError(
              'Duplicate parameter name "$name" in route "$rawPattern".',
            );
          }
          tokens.add(_ParamToken(name));
          continue;
        }

        // Wildcard '*' capture: must consume the rest of the pattern.
        i++;
        final rest = normalized.substring(i);
        if (rest.contains('/')) {
          throw ArgumentError(
            'Wildcard parameter must be the final segment in "$rawPattern".',
          );
        }
        final name = rest.isEmpty ? '*' : rest;
        if (!seenParams.add(name)) {
          throw ArgumentError(
            'Duplicate parameter name "$name" in route "$rawPattern".',
          );
        }
        tokens.add(_WildcardToken(name));
        break;
      }

      staticBuffer.write(ch);
      i++;
    }

    if (staticBuffer.isNotEmpty) {
      tokens.add(_StaticToken(staticBuffer.toString()));
    }
    return tokens;
  }

  static String _decodeSegment(String segment) {
    return segment.contains('%') ? Uri.decodeComponent(segment) : segment;
  }

  static String _decodeWildcard(String raw) {
    if (!raw.contains('%')) {
      return raw;
    }
    return raw.split('/').map(_decodeSegment).join('/');
  }
}

String _joinPaths(String prefix, String path) {
  final normalizedPrefix = ZestRouter.normalizePath(prefix);
  final normalizedPath = ZestRouter.normalizePath(path);
  if (normalizedPath == '/') {
    return normalizedPrefix;
  }
  if (normalizedPrefix == '/') {
    return normalizedPath;
  }
  return '$normalizedPrefix$normalizedPath';
}

final class _RadixNode {
  _RadixNode({this.prefix = ''});

  String prefix;
  final Map<int, _RadixNode> staticChildren = <int, _RadixNode>{};
  _ParamEdge? paramChild;
  _WildcardEdge? wildcardChild;
  final Map<String, ZestHandler> handlers = <String, ZestHandler>{};
  final Map<String, String> routePatterns = <String, String>{};
}

final class _ParamEdge {
  const _ParamEdge(this.name, this.node);
  final String name;
  final _RadixNode node;
}

final class _WildcardEdge {
  const _WildcardEdge(this.name, this.node);
  final String name;
  final _RadixNode node;
}

sealed class _PatternToken {
  const _PatternToken();
}

final class _StaticToken extends _PatternToken {
  const _StaticToken(this.text);
  final String text;
}

final class _ParamToken extends _PatternToken {
  const _ParamToken(this.name);
  final String name;
}

final class _WildcardToken extends _PatternToken {
  const _WildcardToken(this.name);
  final String name;
}
