import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../core/zest_app.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/router.dart';
import 'openapi_types.dart';

export 'openapi_types.dart';

/// Metadata describing the API in an OpenAPI 3.0.3 `info` object.
@immutable
class OpenApiInfo {
  /// Creates an [OpenApiInfo].
  const OpenApiInfo({
    this.title = 'Zest API',
    this.version = '1.0.0',
    this.description,
    this.termsOfService,
    this.contactName,
    this.contactEmail,
    this.contactUrl,
    this.licenseName,
    this.licenseUrl,
  });

  /// API title.
  final String title;

  /// API semantic version string.
  final String version;

  /// Optional markdown API overview.
  final String? description;

  /// Optional Terms of Service URL.
  final String? termsOfService;

  /// Optional contact person/organization name.
  final String? contactName;

  /// Optional contact email address.
  final String? contactEmail;

  /// Optional contact URL.
  final String? contactUrl;

  /// Optional license identifier (e.g., `'MIT'`).
  final String? licenseName;

  /// Optional license URL.
  final String? licenseUrl;

  /// Serializes this info block to an OpenAPI 3.0.3 map.
  Map<String, dynamic> toJson() {
    final hasContact =
        contactName != null || contactEmail != null || contactUrl != null;
    final hasLicense = licenseName != null;

    return <String, dynamic>{
      'title': title,
      'version': version,
      if (description != null) 'description': description,
      if (termsOfService != null) 'termsOfService': termsOfService,
      if (hasContact)
        'contact': <String, dynamic>{
          if (contactName != null) 'name': contactName,
          if (contactEmail != null) 'email': contactEmail,
          if (contactUrl != null) 'url': contactUrl,
        },
      if (hasLicense)
        'license': <String, dynamic>{
          'name': licenseName,
          if (licenseUrl != null) 'url': licenseUrl,
        },
    };
  }
}

/// Target server entry in an OpenAPI 3.0.3 `servers` list.
@immutable
class OpenApiServer {
  /// Creates an [OpenApiServer].
  const OpenApiServer({
    required this.url,
    this.description,
  });

  /// Base URL of the API server.
  final String url;

  /// Optional description (e.g., `'Production'`, `'Local Development'`).
  final String? description;

  /// Serializes this server definition to an OpenAPI 3.0.3 map.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'url': url,
        if (description != null) 'description': description,
      };
}

/// Complete generated OpenAPI 3.0.3 specification wrapper returned by
/// [OpenApiGenerator.build] and accepted directly by `FlutterSdkGenerator`.
@immutable
class OpenApiDocument {
  /// Creates an [OpenApiDocument].
  OpenApiDocument({
    required this.info,
    required Map<String, dynamic> spec,
  }) : _spec = Map<String, dynamic>.unmodifiable(spec);

  /// OpenAPI specification version (`3.0.3`).
  static const String openApiVersion = '3.0.3';

  /// Metadata block included in the document.
  final OpenApiInfo info;

  final Map<String, dynamic> _spec;

  /// Returns an unmodifiable OpenAPI 3.0.3 JSON map.
  Map<String, dynamic> toJsonMap() => _spec;

  /// Returns a JSON string encoding of this OpenAPI 3.0.3 document.
  String toJsonString({bool pretty = true}) {
    if (!pretty) {
      return jsonEncode(_spec);
    }
    return const JsonEncoder.withIndent('  ').convert(_spec);
  }
}

/// Zero-reflection OpenAPI 3.0.3 generator building specs directly from
/// [ZestRouter] routes, [ZestSchema] validation rules, and auth requirements.
class OpenApiGenerator {
  /// Creates an [OpenApiGenerator].
  OpenApiGenerator({
    this.info = const OpenApiInfo(),
    List<OpenApiRouteMeta> routes = const <OpenApiRouteMeta>[],
    List<OpenApiServer> servers = const <OpenApiServer>[],
    Map<String, OpenApiSchemaDef> schemas = const <String, OpenApiSchemaDef>{},
    this.securitySchemeName = 'bearerAuth',
    this.alwaysIncludeSecurityScheme = true,
  })  : routes = List<OpenApiRouteMeta>.unmodifiable(routes),
        servers = List<OpenApiServer>.unmodifiable(servers),
        schemas = Map<String, OpenApiSchemaDef>.unmodifiable(schemas);

  /// Creates an [OpenApiGenerator] inspecting every documented route on
  /// [router].
  factory OpenApiGenerator.fromRouter(
    ZestRouter router, {
    OpenApiInfo info = const OpenApiInfo(),
    List<OpenApiServer> servers = const <OpenApiServer>[],
    Map<String, OpenApiSchemaDef> schemas = const <String, OpenApiSchemaDef>{},
    String securitySchemeName = 'bearerAuth',
    bool alwaysIncludeSecurityScheme = true,
  }) {
    return OpenApiGenerator(
      info: info,
      routes: router.routes,
      servers: servers,
      schemas: schemas,
      securitySchemeName: securitySchemeName,
      alwaysIncludeSecurityScheme: alwaysIncludeSecurityScheme,
    );
  }

  /// Creates an [OpenApiGenerator] inspecting every documented route on a [Zest]
  /// application.
  factory OpenApiGenerator.fromApp(
    Zest app, {
    OpenApiInfo info = const OpenApiInfo(),
    List<OpenApiServer>? servers,
    Map<String, OpenApiSchemaDef> schemas = const <String, OpenApiSchemaDef>{},
    String securitySchemeName = 'bearerAuth',
    bool alwaysIncludeSecurityScheme = true,
  }) {
    final resolvedServers = servers ??
        <OpenApiServer>[
          if (app.port != null)
            OpenApiServer(
              url: 'http://localhost:${app.port}',
              description: 'Active local Zest server',
            )
          else
            OpenApiServer(
              url:
                  'http://${app.config.host == '0.0.0.0' ? 'localhost' : app.config.host}:${app.config.port}',
              description: 'Configured ${app.config.env.value} server',
            ),
        ];

    return OpenApiGenerator.fromRouter(
      app.router,
      info: info,
      servers: resolvedServers,
      schemas: schemas,
      securitySchemeName: securitySchemeName,
      alwaysIncludeSecurityScheme: alwaysIncludeSecurityScheme,
    );
  }

  /// API title, version, and contact info.
  final OpenApiInfo info;

  /// Registered HTTP route metadata entries.
  final List<OpenApiRouteMeta> routes;

  /// Target server entries.
  final List<OpenApiServer> servers;

  /// Additional pre-named component schemas merged into `components.schemas`.
  final Map<String, OpenApiSchemaDef> schemas;

  /// Security scheme identifier under `components.securitySchemes`.
  final String securitySchemeName;

  /// Whether to emit `bearerAuth` under `components.securitySchemes` even when
  /// no registered route sets `requiresAuth: true`.
  final bool alwaysIncludeSecurityScheme;

  /// Builds an immutable [OpenApiDocument].
  OpenApiDocument build() => OpenApiDocument(info: info, spec: toJsonMap());

  /// Generates the full OpenAPI 3.0.3 JSON specification map.
  Map<String, dynamic> toJsonMap() {
    final componentSchemas = <String, Map<String, dynamic>>{
      for (final entry in schemas.entries) entry.key: entry.value.toJson(),
    };
    _ensureStandardErrorSchemas(componentSchemas);

    final paths = <String, Map<String, dynamic>>{};
    final usedOperationIds = <String>{};
    var anyAuthRoute = false;

    for (final route in routes) {
      if (route.excludeFromOpenApi) {
        continue;
      }

      final (openApiPath, pathParams) = _convertRoutePath(route.path);
      final operationId = _allocateUniqueOperationId(
        route.operationId ?? _deriveOperationId(route.method, route.path),
        usedOperationIds,
      );

      final parameters = <Map<String, dynamic>>[
        ...pathParams,
        ..._buildQueryParameters(route.querySchema),
      ];

      final operation = <String, dynamic>{
        'operationId': operationId,
        if (route.tags.isNotEmpty) 'tags': route.tags,
        if (route.summary != null) 'summary': route.summary,
        if (route.description != null) 'description': route.description,
        if (parameters.isNotEmpty) 'parameters': parameters,
      };

      final requestBodyDef = route.requestSchema;
      if (requestBodyDef != null) {
        final schemaEntry = _registerSchemaRef(
          requestBodyDef,
          preferredName:
              route.requestSchemaName ?? '${_upperCamel(operationId)}Request',
          components: componentSchemas,
        );
        operation['requestBody'] = <String, dynamic>{
          'required': true,
          'content': <String, dynamic>{
            'application/json': <String, dynamic>{
              'schema': schemaEntry,
            },
          },
        };
      }

      final successCode = route.successStatusCode ??
          ((route.method == 'DELETE' && route.responseSchema == null)
              ? HttpStatus.noContent
              : HttpStatus.ok);

      final responses = <String, dynamic>{
        '$successCode': _buildSuccessResponse(
          statusCode: successCode,
          responseSchema: route.responseSchema,
          preferredName:
              route.responseSchemaName ?? '${_upperCamel(operationId)}Response',
          components: componentSchemas,
        ),
        ..._buildZestErrorResponses(
          hasAuth: route.requiresAuth,
          hasRoles: route.roles.isNotEmpty,
        ),
      };
      operation['responses'] = responses;

      if (route.requiresAuth) {
        anyAuthRoute = true;
        operation['security'] = <Map<String, dynamic>>[
          <String, dynamic>{
            securitySchemeName: route.roles,
          },
        ];
      }

      final methodsForPath =
          paths.putIfAbsent(openApiPath, () => <String, dynamic>{});
      for (final httpMethod in _expandHttpMethods(route.method)) {
        methodsForPath[httpMethod] = operation;
      }
    }

    final components = <String, dynamic>{
      'schemas': componentSchemas,
      if (anyAuthRoute || alwaysIncludeSecurityScheme)
        'securitySchemes': <String, dynamic>{
          securitySchemeName: <String, dynamic>{
            'type': 'http',
            'scheme': 'bearer',
            'bearerFormat': 'JWT',
          },
        },
    };

    return <String, dynamic>{
      'openapi': OpenApiDocument.openApiVersion,
      'info': info.toJson(),
      if (servers.isNotEmpty)
        'servers': servers.map((OpenApiServer s) => s.toJson()).toList(),
      'paths': paths,
      'components': components,
    };
  }

  /// Generates the OpenAPI 3.0.3 JSON string representation.
  String toJsonString({bool pretty = true}) {
    final map = toJsonMap();
    if (!pretty) {
      return jsonEncode(map);
    }
    return const JsonEncoder.withIndent('  ').convert(map);
  }

  static Iterable<String> _expandHttpMethods(String method) {
    if (method == 'ANY') {
      return const <String>['get', 'post', 'put', 'patch', 'delete'];
    }
    return <String>[method.toLowerCase()];
  }

  static (String, List<Map<String, dynamic>>) _convertRoutePath(String path) {
    final normalized = ZestRouter.normalizePath(path);
    if (normalized == '/') {
      return ('/', const <Map<String, dynamic>>[]);
    }

    final segments = normalized.substring(1).split('/');
    final converted = <String>[];
    final parameters = <Map<String, dynamic>>[];

    for (final segment in segments) {
      if (segment.startsWith(':') && segment.length > 1) {
        final name = segment.substring(1);
        converted.add('{$name}');
        parameters.add(<String, dynamic>{
          'name': name,
          'in': 'path',
          'required': true,
          'schema': <String, dynamic>{'type': 'string'},
        });
      } else if (segment.startsWith('*') && segment.length > 1) {
        final name = segment.substring(1);
        converted.add('{$name}');
        parameters.add(<String, dynamic>{
          'name': name,
          'in': 'path',
          'required': true,
          'schema': <String, dynamic>{'type': 'string'},
        });
      } else {
        converted.add(segment);
      }
    }

    return ('/${converted.join('/')}', parameters);
  }

  static List<Map<String, dynamic>> _buildQueryParameters(dynamic querySchema) {
    if (querySchema == null) {
      return const <Map<String, dynamic>>[];
    }
    final schemaDef = OpenApiSchemaDef.coerce(querySchema);
    final props = schemaDef?.properties;
    if (props == null || props.isEmpty) {
      return const <Map<String, dynamic>>[];
    }

    final requiredSet = schemaDef!.requiredFields.toSet();
    return <Map<String, dynamic>>[
      for (final entry in props.entries)
        <String, dynamic>{
          'name': entry.key,
          'in': 'query',
          'required': requiredSet.contains(entry.key),
          'schema': entry.value.toJson(),
        },
    ];
  }

  static Map<String, dynamic> _registerSchemaRef(
    OpenApiSchemaDef def, {
    required String preferredName,
    required Map<String, Map<String, dynamic>> components,
  }) {
    if (def.ref != null) {
      return def.toJson();
    }
    if (def.type == 'object' ||
        (def.properties != null && def.properties!.isNotEmpty)) {
      final jsonDef = def.toJson();
      final candidate = _allocateOrReuseSchemaName(
        preferredName,
        jsonDef,
        components,
      );
      components[candidate] = jsonDef;
      return <String, dynamic>{r'$ref': '#/components/schemas/$candidate'};
    }
    return def.toJson();
  }

  static Map<String, dynamic> _buildSuccessResponse({
    required int statusCode,
    required OpenApiSchemaDef? responseSchema,
    required String preferredName,
    required Map<String, Map<String, dynamic>> components,
  }) {
    final description = statusCode == HttpStatus.noContent
        ? 'No Content'
        : statusCode == HttpStatus.created
            ? 'Created'
            : 'Success';

    if (responseSchema == null) {
      return <String, dynamic>{'description': description};
    }

    final schemaRef = _registerSchemaRef(
      responseSchema,
      preferredName: preferredName,
      components: components,
    );
    return <String, dynamic>{
      'description': description,
      'content': <String, dynamic>{
        'application/json': <String, dynamic>{
          'schema': schemaRef,
        },
      },
    };
  }

  static void _ensureStandardErrorSchemas(
    Map<String, Map<String, dynamic>> components,
  ) {
    components.putIfAbsent(
      'ZestErrorResponse',
      () => <String, dynamic>{
        'type': 'object',
        'required': <String>['statusCode', 'code', 'message'],
        'properties': <String, dynamic>{
          'statusCode': <String, dynamic>{'type': 'integer'},
          'code': <String, dynamic>{'type': 'string'},
          'message': <String, dynamic>{'type': 'string'},
          'details': <String, dynamic>{
            'type': 'object',
            'additionalProperties': true,
          },
        },
      },
    );

    components.putIfAbsent(
      'ZestValidationErrorResponse',
      () => <String, dynamic>{
        'type': 'object',
        'required': <String>['statusCode', 'code', 'message', 'details'],
        'properties': <String, dynamic>{
          'statusCode': <String, dynamic>{'type': 'integer', 'example': 422},
          'code': <String, dynamic>{
            'type': 'string',
            'example': 'VALIDATION_ERROR',
          },
          'message': <String, dynamic>{'type': 'string'},
          'details': <String, dynamic>{
            'type': 'object',
            'properties': <String, dynamic>{
              'fieldErrors': <String, dynamic>{
                'type': 'object',
                'additionalProperties': <String, dynamic>{
                  'type': 'array',
                  'items': <String, dynamic>{'type': 'string'},
                },
              },
            },
          },
        },
      },
    );
  }

  static Map<String, dynamic> _buildZestErrorResponses({
    required bool hasAuth,
    required bool hasRoles,
  }) {
    Map<String, dynamic> errorEntry(String description, String schemaName) {
      return <String, dynamic>{
        'description': description,
        'content': <String, dynamic>{
          'application/json': <String, dynamic>{
            'schema': <String, dynamic>{
              r'$ref': '#/components/schemas/$schemaName',
            },
          },
        },
      };
    }

    return <String, dynamic>{
      '400': errorEntry('Bad Request', 'ZestErrorResponse'),
      if (hasAuth || hasRoles)
        '401': errorEntry('Unauthorized', 'ZestErrorResponse'),
      if (hasRoles || hasAuth)
        '403': errorEntry('Forbidden', 'ZestErrorResponse'),
      '404': errorEntry('Not Found', 'ZestErrorResponse'),
      '422': errorEntry(
        'Validation Error',
        'ZestValidationErrorResponse',
      ),
      '429': errorEntry('Too Many Requests', 'ZestErrorResponse'),
      '500': errorEntry('Internal Server Error', 'ZestErrorResponse'),
    };
  }

  static String _deriveOperationId(String method, String path) {
    final normalized = ZestRouter.normalizePath(path);
    final verb = method.toLowerCase();
    if (normalized == '/') {
      return '${verb}Root';
    }
    final buffer = StringBuffer(verb);
    final segments = normalized.substring(1).split('/');
    for (final segment in segments) {
      final cleaned = segment.startsWith(':') || segment.startsWith('*')
          ? 'By${_upperCamel(segment.substring(1))}'
          : _upperCamel(segment);
      buffer.write(cleaned);
    }
    return buffer.toString();
  }

  static String _allocateUniqueOperationId(
    String candidate,
    Set<String> used,
  ) {
    if (used.add(candidate)) {
      return candidate;
    }
    var index = 2;
    while (!used.add('$candidate$index')) {
      index++;
    }
    return '$candidate$index';
  }

  static String _allocateOrReuseSchemaName(
    String candidate,
    Map<String, dynamic> jsonDef,
    Map<String, Map<String, dynamic>> components,
  ) {
    final existing = components[candidate];
    if (existing == null || _deepEquals(existing, jsonDef)) {
      return candidate;
    }
    var index = 2;
    while (true) {
      final nextName = '$candidate$index';
      final nextExisting = components[nextName];
      if (nextExisting == null || _deepEquals(nextExisting, jsonDef)) {
        return nextName;
      }
      index++;
    }
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b) || a == b) {
      return true;
    }
    if (a is Map<dynamic, dynamic> && b is Map<dynamic, dynamic>) {
      if (a.length != b.length) {
        return false;
      }
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key) ||
            !_deepEquals(entry.value, b[entry.key])) {
          return false;
        }
      }
      return true;
    }
    if (a is List<dynamic> && b is List<dynamic>) {
      if (a.length != b.length) {
        return false;
      }
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) {
          return false;
        }
      }
      return true;
    }
    return false;
  }

  static String _upperCamel(String input) {
    final parts =
        input.split(RegExp(r'[^a-zA-Z0-9]+')).where((String s) => s.isNotEmpty);
    final buffer = StringBuffer();
    for (final part in parts) {
      buffer
        ..write(part[0].toUpperCase())
        ..write(part.substring(1));
    }
    return buffer.toString();
  }
}

/// Built-in OpenAPI specification & Swagger UI helpers on [Zest].
extension ZestOpenApiAppExtension on Zest {
  /// Registers a `GET` endpoint serving the generated OpenAPI 3.0.3 JSON spec
  /// at [path] (defaults to `'/openapi.json'`) and returns `this`.
  Zest serveOpenApi({
    String path = '/openapi.json',
    OpenApiInfo info = const OpenApiInfo(),
    List<OpenApiServer>? servers,
    Map<String, OpenApiSchemaDef> schemas = const <String, OpenApiSchemaDef>{},
    bool pretty = true,
  }) {
    String? cachedSpec;
    var cachedRouteCount = -1;

    get(
      path,
      (ZestRequest req) {
        final currentCount = router.routes.length;
        if (cachedSpec == null || cachedRouteCount != currentCount) {
          cachedRouteCount = currentCount;
          cachedSpec = OpenApiGenerator.fromApp(
            this,
            info: info,
            servers: servers,
            schemas: schemas,
          ).toJsonString(pretty: pretty);
        }
        return ZestResponse.rawJson(cachedSpec!);
      },
      excludeFromOpenApi: true,
    );
    return this;
  }

  /// Registers both the OpenAPI JSON endpoint ([specPath]) and an optional
  /// self-contained Swagger UI documentation endpoint ([docsPath]) when
  /// [serveSwaggerUi] is `true`.
  Zest enableOpenApi({
    String specPath = '/openapi.json',
    String docsPath = '/docs',
    bool serveSwaggerUi = true,
    OpenApiInfo info = const OpenApiInfo(),
    List<OpenApiServer>? servers,
    Map<String, OpenApiSchemaDef> schemas = const <String, OpenApiSchemaDef>{},
    bool pretty = true,
  }) {
    serveOpenApi(
      path: specPath,
      info: info,
      servers: servers,
      schemas: schemas,
      pretty: pretty,
    );

    if (serveSwaggerUi) {
      final html = _buildSwaggerUiHtml(title: info.title, specPath: specPath);
      final htmlBytes = utf8.encode(html);
      get(
        docsPath,
        (ZestRequest req) => ZestResponse.bytes(
          htmlBytes,
          contentType: 'text/html; charset=utf-8',
        ),
        excludeFromOpenApi: true,
      );
    }

    return this;
  }
}

String _buildSwaggerUiHtml({
  required String title,
  required String specPath,
}) {
  const htmlEscape = HtmlEscape();
  final safeTitle = htmlEscape.convert(title);
  final safeSpecJson = jsonEncode(specPath);

  return '''
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>$safeTitle — Swagger UI</title>
  <link rel="stylesheet" href="https://unpkg.com/swagger-ui-dist@5/swagger-ui.css" />
</head>
<body>
  <div id="swagger-ui"></div>
  <script src="https://unpkg.com/swagger-ui-dist@5/swagger-ui-bundle.js"></script>
  <script>
    window.onload = function () {
      window.ui = SwaggerUIBundle({
        url: $safeSpecJson,
        dom_id: '#swagger-ui',
        presets: [SwaggerUIBundle.presets.apis]
      });
    };
  </script>
</body>
</html>
''';
}
