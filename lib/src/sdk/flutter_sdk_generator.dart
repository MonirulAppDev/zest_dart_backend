import 'package:meta/meta.dart';

import '../openapi/openapi_generator.dart';

/// Configuration options controlling generated Dart/Flutter SDK files.
@immutable
class FlutterSdkConfig {
  /// Creates a [FlutterSdkConfig].
  FlutterSdkConfig({
    this.packageName = 'zest_client',
    this.clientClassName = 'ZestApiClient',
    this.baseUrlPlaceholder = 'http://localhost:8080',
    this.generatePubspec = true,
  }) {
    if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(packageName)) {
      throw ArgumentError.value(
        packageName,
        'packageName',
        'packageName must be lowercase_with_underscores starting with a letter.',
      );
    }
    if (!RegExp(r'^[A-Z][a-zA-Z0-9_]*$').hasMatch(clientClassName)) {
      throw ArgumentError.value(
        clientClassName,
        'clientClassName',
        'clientClassName must be UpperCamelCase starting with a letter.',
      );
    }
  }

  /// Generated Dart/Flutter package name (`pubspec.yaml` & barrel file name).
  final String packageName;

  /// Generated HTTP client class name.
  final String clientClassName;

  /// Default base URL placeholder used in client constructors.
  final String baseUrlPlaceholder;

  /// Whether to include a ready-to-use `pubspec.yaml` file in generated output.
  final bool generatePubspec;
}

/// Represents a single generated file produced by [FlutterSdkGenerator].
@immutable
class GeneratedSdkFile {
  /// Creates a [GeneratedSdkFile].
  const GeneratedSdkFile({
    required this.path,
    required this.content,
  });

  /// Relative output path inside the generated SDK package.
  final String path;

  /// Complete UTF-8 Dart/YAML source content.
  final String content;
}

final class _SdkModelDef {
  _SdkModelDef({
    required this.className,
    required this.fileName,
    required this.fields,
    this.description,
  });

  final String className;
  final String fileName;
  final List<_SdkFieldDef> fields;
  final String? description;
}

final class _SdkFieldDef {
  _SdkFieldDef({
    required this.jsonName,
    required this.dartName,
    required this.dartType,
    required this.isRequired,
    required this.fromJsonExpr,
    required this.toJsonExpr,
    this.description,
  });

  final String jsonName;
  final String dartName;
  final String dartType;
  final bool isRequired;
  final String fromJsonExpr;
  final String toJsonExpr;
  final String? description;
}

final class _SdkOperationDef {
  _SdkOperationDef({
    required this.methodName,
    required this.httpMethod,
    required this.path,
    required this.pathParams,
    required this.queryParams,
    required this.bodyType,
    required this.returnType,
    required this.returnKind,
    required this.requiresAuth,
    this.summary,
    this.returnModelClass,
  });

  final String methodName;
  final String httpMethod;
  final String path;
  final List<_SdkParamDef> pathParams;
  final List<_SdkParamDef> queryParams;
  final String? bodyType;
  final String returnType;
  final _ReturnDecodeKind returnKind;
  final String? returnModelClass;
  final bool requiresAuth;
  final String? summary;
}

enum _ReturnDecodeKind {
  voidReturn,
  model,
  modelList,
  jsonMap,
  dynamicList,
  primitive,
}

final class _SdkParamDef {
  _SdkParamDef({
    required this.wireName,
    required this.dartName,
    required this.dartType,
    required this.isRequired,
    required this.isList,
  });

  final String wireName;
  final String dartName;
  final String dartType;
  final bool isRequired;
  final bool isList;
}

/// Zero-reflection code generator producing null-safe, strongly-typed
/// Dart/Flutter client SDK packages from an OpenAPI 3.0.3 specification.
class FlutterSdkGenerator {
  /// Creates a [FlutterSdkGenerator].
  const FlutterSdkGenerator({
    FlutterSdkConfig? config,
  }) : _config = config;

  final FlutterSdkConfig? _config;

  /// Effective SDK generation configuration.
  FlutterSdkConfig get config => _config ?? FlutterSdkConfig();

  static const Set<String> _builtInErrorSchemas = <String>{
    'ZestErrorResponse',
    'ZestValidationErrorResponse',
  };

  static const Set<String> _dartReservedWords = <String>{
    'abstract',
    'as',
    'assert',
    'async',
    'await',
    'base',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'continue',
    'covariant',
    'default',
    'deferred',
    'do',
    'dynamic',
    'else',
    'enum',
    'export',
    'extends',
    'extension',
    'external',
    'factory',
    'false',
    'final',
    'finally',
    'for',
    'function',
    'get',
    'hide',
    'if',
    'implements',
    'import',
    'in',
    'interface',
    'is',
    'late',
    'library',
    'mixin',
    'new',
    'null',
    'on',
    'operator',
    'part',
    'required',
    'rethrow',
    'return',
    'sealed',
    'set',
    'show',
    'static',
    'super',
    'switch',
    'sync',
    'this',
    'throw',
    'true',
    'try',
    'typedef',
    'var',
    'void',
    'while',
    'with',
    'yield',
  };

  /// Generates SDK source files from an [OpenApiDocument].
  List<GeneratedSdkFile> generateFromDocument(OpenApiDocument document) {
    return generate(document.toJsonMap());
  }

  /// Generates SDK source files directly from an [OpenApiGenerator].
  List<GeneratedSdkFile> generateFromGenerator(OpenApiGenerator generator) {
    return generate(generator.toJsonMap());
  }

  /// Generates a `path -> content` map from an OpenAPI 3.0.3 JSON map.
  Map<String, String> generateFiles(Map<String, dynamic> openApiSpec) {
    final files = generate(openApiSpec);
    return Map<String, String>.unmodifiable(<String, String>{
      for (final file in files) file.path: file.content,
    });
  }

  /// Generates a `path -> content` map from an [OpenApiDocument].
  Map<String, String> generateFilesFromDocument(OpenApiDocument document) {
    return generateFiles(document.toJsonMap());
  }

  /// Generates a `path -> content` map from an [OpenApiGenerator].
  Map<String, String> generateFilesFromGenerator(OpenApiGenerator generator) {
    return generateFiles(generator.toJsonMap());
  }

  /// Generates ordered [GeneratedSdkFile]s from an OpenAPI 3.0.3 JSON map.
  List<GeneratedSdkFile> generate(Map<String, dynamic> openApiSpec) {
    final cfg = config;
    final info = _asStringMap(openApiSpec['info']);
    final apiTitle = info['title'] as String? ?? 'Zest API';
    final apiVersion = info['version'] as String? ?? '1.0.0';
    final baseUrl = _resolveBaseUrl(openApiSpec, cfg.baseUrlPlaceholder);

    final rawSchemas = _extractComponentSchemas(openApiSpec);
    final models = <String, _SdkModelDef>{};

    for (final entry in rawSchemas.entries) {
      if (_builtInErrorSchemas.contains(entry.key)) {
        continue;
      }
      _collectObjectModel(
        schemaName: entry.key,
        schemaMap: entry.value,
        models: models,
      );
    }

    final operations = _parseOperations(openApiSpec, models);

    final files = <GeneratedSdkFile>[];
    if (cfg.generatePubspec) {
      files.add(
        GeneratedSdkFile(
          path: 'pubspec.yaml',
          content: _renderPubspec(cfg.packageName, apiTitle, apiVersion),
        ),
      );
    }

    files.add(
      GeneratedSdkFile(
        path: 'lib/src/core/api_types.dart',
        content: _renderApiTypes(),
      ),
    );

    final sortedModelNames = models.keys.toList()..sort();
    for (final modelName in sortedModelNames) {
      final model = models[modelName]!;
      files.add(
        GeneratedSdkFile(
          path: 'lib/src/models/${model.fileName}.dart',
          content: _renderModelFile(model, models),
        ),
      );
    }

    final clientFileName = _toSnakeCase(cfg.clientClassName);
    files.add(
      GeneratedSdkFile(
        path: 'lib/src/client/$clientFileName.dart',
        content: _renderClientFile(
          config: cfg,
          baseUrl: baseUrl,
          apiTitle: apiTitle,
          models: models,
          operations: operations,
        ),
      ),
    );

    files.add(
      GeneratedSdkFile(
        path: 'lib/${cfg.packageName}.dart',
        content: _renderBarrelFile(
          cfg: cfg,
          clientFileName: clientFileName,
          models: models,
          sortedModelNames: sortedModelNames,
        ),
      ),
    );

    return List<GeneratedSdkFile>.unmodifiable(files);
  }

  void _collectObjectModel({
    required String schemaName,
    required Map<String, dynamic> schemaMap,
    required Map<String, _SdkModelDef> models,
  }) {
    final safeClassName = _toUpperCamel(schemaName);
    if (models.containsKey(safeClassName)) {
      return;
    }

    final properties = _asStringMap(schemaMap['properties']);
    final requiredSet = <String>{
      for (final item in _asDynamicList(schemaMap['required']))
        if (item is String) item,
    };

    final fields = <_SdkFieldDef>[];
    final usedDartNames = <String>{};

    // Reserve placeholder first to guard against self-referential recursion.
    models[safeClassName] = _SdkModelDef(
      className: safeClassName,
      fileName: _toSnakeCase(safeClassName),
      fields: fields,
      description: schemaMap['description'] as String?,
    );

    for (final entry in properties.entries) {
      final jsonKey = entry.key;
      final propMap = _asStringMap(entry.value);
      final isRequired =
          requiredSet.contains(jsonKey) && propMap['nullable'] != true;
      final dartName = _allocateUniqueDartName(jsonKey, usedDartNames);
      final typeInfo = _resolveFieldType(
        parentClass: safeClassName,
        fieldName: jsonKey,
        schemaMap: propMap,
        isRequired: isRequired,
        models: models,
      );

      fields.add(
        _SdkFieldDef(
          jsonName: jsonKey,
          dartName: dartName,
          dartType: typeInfo.dartType,
          isRequired: isRequired,
          fromJsonExpr: typeInfo.fromJsonExpr(jsonKey),
          toJsonExpr: typeInfo.toJsonExpr(dartName),
          description: propMap['description'] as String?,
        ),
      );
    }
  }

  _ResolvedTypeInfo _resolveFieldType({
    required String parentClass,
    required String fieldName,
    required Map<String, dynamic> schemaMap,
    required bool isRequired,
    required Map<String, _SdkModelDef> models,
  }) {
    final ref = schemaMap[r'$ref'] as String?;
    if (ref != null) {
      final refName = _extractRefName(ref);
      final modelClass = _toUpperCamel(refName);
      return _ResolvedTypeInfo(
        baseType: modelClass,
        isRequired: isRequired,
        fromJsonBuilder: (String key) => isRequired
            ? '$modelClass.fromJson(json[${_quote(key)}] as Map<String, dynamic>)'
            : 'json[${_quote(key)}] == null ? null : $modelClass.fromJson(json[${_quote(key)}] as Map<String, dynamic>)',
        toJsonBuilder: (String name) =>
            isRequired ? '$name.toJson()' : '$name?.toJson()',
      );
    }

    final type = schemaMap['type'] as String? ?? 'dynamic';
    final format = schemaMap['format'] as String?;

    if (type == 'object' && schemaMap['properties'] != null) {
      final nestedName = '$parentClass${_toUpperCamel(fieldName)}';
      _collectObjectModel(
        schemaName: nestedName,
        schemaMap: schemaMap,
        models: models,
      );
      return _ResolvedTypeInfo(
        baseType: nestedName,
        isRequired: isRequired,
        fromJsonBuilder: (String key) => isRequired
            ? '$nestedName.fromJson(json[${_quote(key)}] as Map<String, dynamic>)'
            : 'json[${_quote(key)}] == null ? null : $nestedName.fromJson(json[${_quote(key)}] as Map<String, dynamic>)',
        toJsonBuilder: (String name) =>
            isRequired ? '$name.toJson()' : '$name?.toJson()',
      );
    }

    if (type == 'array') {
      final itemsMap = _asStringMap(schemaMap['items']);
      final itemInfo = _resolveArrayItemType(
        parentClass: parentClass,
        fieldName: fieldName,
        itemSchema: itemsMap,
        models: models,
      );
      final listType = 'List<${itemInfo.baseType}>';
      return _ResolvedTypeInfo(
        baseType: listType,
        isRequired: isRequired,
        fromJsonBuilder: (String key) {
          final qKey = _quote(key);
          final mapper =
              '(json[$qKey] as List<dynamic>${isRequired ? '' : '?'})'
              '${isRequired ? '' : '?'}.map((dynamic e) => ${itemInfo.itemFromDynamic('e')}).toList()';
          return mapper;
        },
        toJsonBuilder: (String name) {
          if (itemInfo.itemToJson == null) {
            return name;
          }
          final q = isRequired ? '' : '?';
          return '$name$q.map((${itemInfo.baseType} e) => ${itemInfo.itemToJson!('e')}).toList()';
        },
      );
    }

    if (type == 'string' && format == 'date-time') {
      return _ResolvedTypeInfo(
        baseType: 'DateTime',
        isRequired: isRequired,
        fromJsonBuilder: (String key) => isRequired
            ? 'DateTime.parse(json[${_quote(key)}] as String)'
            : 'json[${_quote(key)}] == null ? null : DateTime.parse(json[${_quote(key)}] as String)',
        toJsonBuilder: (String name) =>
            isRequired ? '$name.toIso8601String()' : '$name?.toIso8601String()',
      );
    }

    if (type == 'integer') {
      return _ResolvedTypeInfo(
        baseType: 'int',
        isRequired: isRequired,
        fromJsonBuilder: (String key) => isRequired
            ? '(json[${_quote(key)}] as num).toInt()'
            : '(json[${_quote(key)}] as num?)?.toInt()',
        toJsonBuilder: (String name) => name,
      );
    }

    if (type == 'number') {
      return _ResolvedTypeInfo(
        baseType: 'double',
        isRequired: isRequired,
        fromJsonBuilder: (String key) => isRequired
            ? '(json[${_quote(key)}] as num).toDouble()'
            : '(json[${_quote(key)}] as num?)?.toDouble()',
        toJsonBuilder: (String name) => name,
      );
    }

    if (type == 'boolean') {
      return _ResolvedTypeInfo(
        baseType: 'bool',
        isRequired: isRequired,
        fromJsonBuilder: (String key) =>
            'json[${_quote(key)}] as bool${isRequired ? '' : '?'}',
        toJsonBuilder: (String name) => name,
      );
    }

    if (type == 'object') {
      return _ResolvedTypeInfo(
        baseType: 'Map<String, dynamic>',
        isRequired: isRequired,
        fromJsonBuilder: (String key) =>
            'json[${_quote(key)}] as Map<String, dynamic>${isRequired ? '' : '?'}',
        toJsonBuilder: (String name) => name,
      );
    }

    if (type == 'string') {
      return _ResolvedTypeInfo(
        baseType: 'String',
        isRequired: isRequired,
        fromJsonBuilder: (String key) =>
            'json[${_quote(key)}] as String${isRequired ? '' : '?'}',
        toJsonBuilder: (String name) => name,
      );
    }

    return _ResolvedTypeInfo(
      baseType: 'Object?',
      isRequired: true,
      fromJsonBuilder: (String key) => 'json[${_quote(key)}]',
      toJsonBuilder: (String name) => name,
    );
  }

  _ArrayItemInfo _resolveArrayItemType({
    required String parentClass,
    required String fieldName,
    required Map<String, dynamic> itemSchema,
    required Map<String, _SdkModelDef> models,
  }) {
    final ref = itemSchema[r'$ref'] as String?;
    if (ref != null) {
      final cls = _toUpperCamel(_extractRefName(ref));
      return _ArrayItemInfo(
        baseType: cls,
        itemFromDynamic: (String v) =>
            '$cls.fromJson($v as Map<String, dynamic>)',
        itemToJson: (String v) => '$v.toJson()',
      );
    }

    final type = itemSchema['type'] as String? ?? 'dynamic';
    final format = itemSchema['format'] as String?;

    if (type == 'object' && itemSchema['properties'] != null) {
      final singular = fieldName.endsWith('s') && fieldName.length > 1
          ? fieldName.substring(0, fieldName.length - 1)
          : '${fieldName}Item';
      final nestedName = '$parentClass${_toUpperCamel(singular)}';
      _collectObjectModel(
        schemaName: nestedName,
        schemaMap: itemSchema,
        models: models,
      );
      return _ArrayItemInfo(
        baseType: nestedName,
        itemFromDynamic: (String v) =>
            '$nestedName.fromJson($v as Map<String, dynamic>)',
        itemToJson: (String v) => '$v.toJson()',
      );
    }

    if (type == 'string' && format == 'date-time') {
      return _ArrayItemInfo(
        baseType: 'DateTime',
        itemFromDynamic: (String v) => 'DateTime.parse($v as String)',
        itemToJson: (String v) => '$v.toIso8601String()',
      );
    }

    return switch (type) {
      'string' => _ArrayItemInfo(
          baseType: 'String',
          itemFromDynamic: (String v) => '$v as String',
        ),
      'integer' => _ArrayItemInfo(
          baseType: 'int',
          itemFromDynamic: (String v) => '($v as num).toInt()',
        ),
      'number' => _ArrayItemInfo(
          baseType: 'double',
          itemFromDynamic: (String v) => '($v as num).toDouble()',
        ),
      'boolean' => _ArrayItemInfo(
          baseType: 'bool',
          itemFromDynamic: (String v) => '$v as bool',
        ),
      'object' => _ArrayItemInfo(
          baseType: 'Map<String, dynamic>',
          itemFromDynamic: (String v) => '$v as Map<String, dynamic>',
        ),
      _ => _ArrayItemInfo(
          baseType: 'dynamic',
          itemFromDynamic: (String v) => v,
        ),
    };
  }

  List<_SdkOperationDef> _parseOperations(
    Map<String, dynamic> openApiSpec,
    Map<String, _SdkModelDef> models,
  ) {
    final paths = _asStringMap(openApiSpec['paths']);
    final operations = <_SdkOperationDef>[];
    final usedMethods = <String>{};

    for (final pathEntry in paths.entries) {
      final path = pathEntry.key;
      final methodsMap = _asStringMap(pathEntry.value);

      for (final methodEntry in methodsMap.entries) {
        final httpMethod = methodEntry.key.toUpperCase();
        if (!const <String>{
          'GET',
          'POST',
          'PUT',
          'PATCH',
          'DELETE',
          'HEAD',
          'OPTIONS',
        }.contains(httpMethod)) {
          continue;
        }

        final opMap = _asStringMap(methodEntry.value);
        final rawOpId = opMap['operationId'] as String? ??
            '${httpMethod.toLowerCase()}_${_toSnakeCase(path)}';
        final methodName = _allocateUniqueDartName(rawOpId, usedMethods);

        final usedParamNames = <String>{'headers'};
        final pathParams = <_SdkParamDef>[];
        final queryParams = <_SdkParamDef>[];

        for (final rawParam in _asDynamicList(opMap['parameters'])) {
          final paramMap = _asStringMap(rawParam);
          final location = paramMap['in'] as String?;
          final wireName = paramMap['name'] as String?;
          if (wireName == null) {
            continue;
          }
          final requiredParam = paramMap['required'] == true;
          final schemaMap = _asStringMap(paramMap['schema']);
          final (baseType, isList) = _scalarOrListDartType(schemaMap);
          final dartName = _allocateUniqueDartName(wireName, usedParamNames);
          final paramDef = _SdkParamDef(
            wireName: wireName,
            dartName: dartName,
            dartType: baseType,
            isRequired: requiredParam,
            isList: isList,
          );
          if (location == 'path') {
            pathParams.add(paramDef);
          } else if (location == 'query') {
            queryParams.add(paramDef);
          }
        }

        String? bodyType;
        final requestBody = _asStringMap(opMap['requestBody']);
        final reqJsonSchema = _extractJsonContentSchema(requestBody);
        if (reqJsonSchema != null) {
          bodyType = _resolvePayloadType(
            reqJsonSchema,
            fallbackModelName: '${_toUpperCamel(methodName)}Request',
            models: models,
          );
        }

        final (returnType, returnKind, returnModelClass) = _resolveReturnInfo(
          _asStringMap(opMap['responses']),
          fallbackModelName: '${_toUpperCamel(methodName)}Response',
          models: models,
        );

        final securityList = _asDynamicList(opMap['security']);
        final requiresAuth = securityList.isNotEmpty;

        operations.add(
          _SdkOperationDef(
            methodName: methodName,
            httpMethod: httpMethod,
            path: path,
            pathParams: pathParams,
            queryParams: queryParams,
            bodyType: bodyType,
            returnType: returnType,
            returnKind: returnKind,
            returnModelClass: returnModelClass,
            requiresAuth: requiresAuth,
            summary: opMap['summary'] as String?,
          ),
        );
      }
    }

    return operations;
  }

  (String, _ReturnDecodeKind, String?) _resolveReturnInfo(
    Map<String, dynamic> responses, {
    required String fallbackModelName,
    required Map<String, _SdkModelDef> models,
  }) {
    final successKeys =
        responses.keys.where((String k) => k.startsWith('2')).toList()..sort();
    if (successKeys.isEmpty) {
      return ('void', _ReturnDecodeKind.voidReturn, null);
    }

    final primaryKey = successKeys.first;
    final responseMap = _asStringMap(responses[primaryKey]);
    final schemaMap = _extractJsonContentSchema(responseMap);
    if (schemaMap == null) {
      return ('void', _ReturnDecodeKind.voidReturn, null);
    }

    final ref = schemaMap[r'$ref'] as String?;
    if (ref != null) {
      final cls = _toUpperCamel(_extractRefName(ref));
      return (cls, _ReturnDecodeKind.model, cls);
    }

    final type = schemaMap['type'] as String?;
    if (type == 'array') {
      final items = _asStringMap(schemaMap['items']);
      final itemRef = items[r'$ref'] as String?;
      if (itemRef != null) {
        final cls = _toUpperCamel(_extractRefName(itemRef));
        return ('List<$cls>', _ReturnDecodeKind.modelList, cls);
      }
      if (items['type'] == 'object' && items['properties'] != null) {
        final itemName = '${fallbackModelName}Item';
        _collectObjectModel(
          schemaName: itemName,
          schemaMap: items,
          models: models,
        );
        return ('List<$itemName>', _ReturnDecodeKind.modelList, itemName);
      }
      final (itemType, _) = _scalarOrListDartType(items);
      return ('List<$itemType>', _ReturnDecodeKind.dynamicList, null);
    }

    if (type == 'object' && schemaMap['properties'] != null) {
      _collectObjectModel(
        schemaName: fallbackModelName,
        schemaMap: schemaMap,
        models: models,
      );
      return (fallbackModelName, _ReturnDecodeKind.model, fallbackModelName);
    }

    if (type == 'object') {
      return ('Map<String, dynamic>', _ReturnDecodeKind.jsonMap, null);
    }

    final (primitive, _) = _scalarOrListDartType(schemaMap);
    return (primitive, _ReturnDecodeKind.primitive, null);
  }

  String _resolvePayloadType(
    Map<String, dynamic> schemaMap, {
    required String fallbackModelName,
    required Map<String, _SdkModelDef> models,
  }) {
    final ref = schemaMap[r'$ref'] as String?;
    if (ref != null) {
      return _toUpperCamel(_extractRefName(ref));
    }
    if (schemaMap['type'] == 'object' && schemaMap['properties'] != null) {
      _collectObjectModel(
        schemaName: fallbackModelName,
        schemaMap: schemaMap,
        models: models,
      );
      return fallbackModelName;
    }
    return 'Map<String, dynamic>';
  }

  String _renderPubspec(String packageName, String title, String version) {
    return '''
name: $packageName
description: Auto-generated typed Dart/Flutter client SDK for $title (v$version).
version: $version

environment:
  sdk: ^3.5.0
''';
  }

  String _renderApiTypes() {
    return r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Asynchronous or synchronous Bearer token lookup callback.
typedef TokenProvider = FutureOr<String?> Function();

/// Transport-neutral HTTP request descriptor used by generated Zest clients.
class ZestHttpRequest {
  const ZestHttpRequest({
    required this.method,
    required this.uri,
    this.headers = const <String, String>{},
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

/// Transport-neutral HTTP response wrapper returned by [ZestHttpTransport].
class ZestHttpResponse {
  const ZestHttpResponse({
    required this.statusCode,
    required this.body,
    this.headers = const <String, String>{},
  });

  final int statusCode;
  final String body;
  final Map<String, String> headers;
}

/// Pluggable HTTP transport contract allowing swapping `dart:io`, `http`, or
/// `dio` without modifying generated client methods.
abstract interface class ZestHttpTransport {
  Future<ZestHttpResponse> send(ZestHttpRequest request);
  void close();
}

/// Zero-dependency default transport backed by `dart:io`'s [HttpClient].
class DartIoZestHttpTransport implements ZestHttpTransport {
  DartIoZestHttpTransport({HttpClient? client})
      : _client = client ?? HttpClient(),
        _ownsClient = client == null;

  final HttpClient _client;
  final bool _ownsClient;

  @override
  Future<ZestHttpResponse> send(ZestHttpRequest request) async {
    final httpRequest = await _client.openUrl(request.method, request.uri);
    request.headers.forEach(httpRequest.headers.set);

    final body = request.body;
    if (body != null) {
      httpRequest.add(utf8.encode(body));
    }

    final response = await httpRequest.close();
    final responseBody = await utf8.decodeStream(response);
    final responseHeaders = <String, String>{};
    response.headers.forEach((String name, List<String> values) {
      if (values.isNotEmpty) {
        responseHeaders[name] = values.join(', ');
      }
    });

    return ZestHttpResponse(
      statusCode: response.statusCode,
      body: responseBody,
      headers: responseHeaders,
    );
  }

  @override
  void close() {
    if (_ownsClient) {
      _client.close(force: true);
    }
  }
}

/// Structured exception thrown when a Zest API endpoint responds with a
/// non-2xx HTTP status code.
class ZestApiException implements Exception {
  const ZestApiException({
    required this.statusCode,
    required this.code,
    required this.message,
    this.fieldErrors = const <String, List<String>>{},
    this.details,
    this.rawBody,
  });

  factory ZestApiException.fromResponse(int statusCode, String body) {
    if (body.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final details = decoded['details'] as Map<String, dynamic>?;
          final parsedFieldErrors = <String, List<String>>{};
          final rawFieldErrors = details?['fieldErrors'];
          if (rawFieldErrors is Map<String, dynamic>) {
            for (final entry in rawFieldErrors.entries) {
              final value = entry.value;
              if (value is List<dynamic>) {
                parsedFieldErrors[entry.key] = List<String>.unmodifiable(
                  value.map((dynamic e) => '$e'),
                );
              }
            }
          }
          return ZestApiException(
            statusCode: (decoded['statusCode'] as num?)?.toInt() ?? statusCode,
            code: decoded['code'] as String? ?? 'HTTP_$statusCode',
            message: decoded['message'] as String? ?? 'Request failed.',
            fieldErrors:
                Map<String, List<String>>.unmodifiable(parsedFieldErrors),
            details: details,
            rawBody: body,
          );
        }
      } catch (_) {
        // Fallback to plain-text error representation below.
      }
    }

    return ZestApiException(
      statusCode: statusCode,
      code: 'HTTP_$statusCode',
      message: body.isNotEmpty ? body : 'Request failed with status $statusCode.',
      rawBody: body,
    );
  }

  final int statusCode;
  final String code;
  final String message;
  final Map<String, List<String>> fieldErrors;
  final Map<String, dynamic>? details;
  final String? rawBody;

  @override
  String toString() => 'ZestApiException($statusCode, $code): $message';
}

/// Sealed result wrapper for optional non-throwing call sites.
sealed class ZestApiResult<T> {
  const ZestApiResult();
}

/// Successful API response holding [data].
final class ZestApiSuccess<T> extends ZestApiResult<T> {
  const ZestApiSuccess(this.data);
  final T data;
}

/// Failed API response holding [error].
final class ZestApiFailure<T> extends ZestApiResult<T> {
  const ZestApiFailure(this.error);
  final ZestApiException error;
}
''';
  }

  String _renderModelFile(
    _SdkModelDef model,
    Map<String, _SdkModelDef> allModels,
  ) {
    final buffer = StringBuffer();
    final referencedFiles = <String>{};

    for (final field in model.fields) {
      final candidateBase = field.dartType
          .replaceAll('List<', '')
          .replaceAll('>', '')
          .replaceAll('?', '');
      final targetModel = allModels[candidateBase];
      if (targetModel != null && targetModel.className != model.className) {
        referencedFiles.add('${targetModel.fileName}.dart');
      }
    }

    final sortedImports = referencedFiles.toList()..sort();
    for (final importPath in sortedImports) {
      buffer.writeln("import '$importPath';");
    }
    if (sortedImports.isNotEmpty) {
      buffer.writeln();
    }

    if (model.description != null) {
      buffer.writeln('/// ${model.description}');
    }
    buffer.writeln('class ${model.className} {');
    buffer.write('  const ${model.className}(');
    if (model.fields.isNotEmpty) {
      buffer.writeln('{');
      for (final field in model.fields) {
        final reqPrefix = field.isRequired ? 'required ' : '';
        buffer.writeln('    ${reqPrefix}this.${field.dartName},');
      }
      buffer.write('  }');
    }
    buffer.writeln(');');
    buffer.writeln();

    // fromJson factory
    buffer.writeln(
      '  factory ${model.className}.fromJson(Map<String, dynamic> json) {',
    );
    buffer.writeln('    return ${model.className}(');
    for (final field in model.fields) {
      buffer.writeln('      ${field.dartName}: ${field.fromJsonExpr},');
    }
    buffer.writeln('    );');
    buffer.writeln('  }');
    buffer.writeln();

    // Final fields
    for (final field in model.fields) {
      if (field.description != null) {
        buffer.writeln('  /// ${field.description}');
      }
      buffer.writeln('  final ${field.dartType} ${field.dartName};');
    }
    if (model.fields.isNotEmpty) {
      buffer.writeln();
    }

    // toJson
    buffer.writeln('  Map<String, dynamic> toJson() {');
    buffer.writeln('    return <String, dynamic>{');
    for (final field in model.fields) {
      final key = _quote(field.jsonName);
      if (field.isRequired) {
        buffer.writeln('      $key: ${field.toJsonExpr},');
      } else {
        buffer.writeln(
          '      if (${field.dartName} != null) $key: ${field.toJsonExpr},',
        );
      }
    }
    buffer.writeln('    };');
    buffer.writeln('  }');
    buffer.writeln();

    // copyWith
    buffer.write('  ${model.className} copyWith(');
    if (model.fields.isNotEmpty) {
      buffer.writeln('{');
      for (final field in model.fields) {
        final nullableType = field.dartType.endsWith('?')
            ? field.dartType
            : '${field.dartType}?';
        buffer.writeln('    $nullableType ${field.dartName},');
      }
      buffer.write('  }');
    }
    buffer.writeln(') {');
    buffer.writeln('    return ${model.className}(');
    for (final field in model.fields) {
      buffer.writeln(
        '      ${field.dartName}: ${field.dartName} ?? this.${field.dartName},',
      );
    }
    buffer.writeln('    );');
    buffer.writeln('  }');
    buffer.writeln('}');

    return buffer.toString();
  }

  String _renderClientFile({
    required FlutterSdkConfig config,
    required String baseUrl,
    required String apiTitle,
    required Map<String, _SdkModelDef> models,
    required List<_SdkOperationDef> operations,
  }) {
    final buffer = StringBuffer();
    buffer.writeln("import 'dart:convert';");
    buffer.writeln();
    buffer.writeln("import '../core/api_types.dart';");

    final modelImports = <String>{};
    for (final op in operations) {
      if (op.bodyType != null && models.containsKey(op.bodyType)) {
        modelImports.add('../models/${models[op.bodyType]!.fileName}.dart');
      }
      if (op.returnModelClass != null &&
          models.containsKey(op.returnModelClass)) {
        modelImports
            .add('../models/${models[op.returnModelClass]!.fileName}.dart');
      }
    }
    for (final imp in modelImports.toList()..sort()) {
      buffer.writeln("import '$imp';");
    }

    buffer.writeln();
    buffer.writeln('/// Auto-generated typed API client for $apiTitle.');
    buffer.writeln('class ${config.clientClassName} {');
    buffer.writeln('''
  ${config.clientClassName}({
    String baseUrl = ${_quote(baseUrl)},
    this.tokenProvider,
    ZestHttpTransport? transport,
    Map<String, String> defaultHeaders = const <String, String>{},
  })  : _baseUrl = baseUrl.endsWith('/')
            ? baseUrl.substring(0, baseUrl.length - 1)
            : baseUrl,
        _transport = transport ?? DartIoZestHttpTransport(),
        _defaultHeaders = Map<String, String>.unmodifiable(defaultHeaders);

  final String _baseUrl;

  /// Optional callback supplying Bearer access tokens for authenticated routes.
  final TokenProvider? tokenProvider;

  final ZestHttpTransport _transport;
  final Map<String, String> _defaultHeaders;
''');

    for (final op in operations) {
      if (op.summary != null) {
        buffer.writeln('  /// ${op.summary}');
      }
      buffer.write('  Future<${op.returnType}> ${op.methodName}(');
      final hasParams = op.pathParams.isNotEmpty ||
          op.queryParams.isNotEmpty ||
          op.bodyType != null;

      if (hasParams) {
        buffer.writeln('{');
        for (final p in op.pathParams) {
          buffer.writeln('    required ${p.dartType} ${p.dartName},');
        }
        for (final q in op.queryParams) {
          final req = q.isRequired ? 'required ' : '';
          final qType = q.isRequired ? q.dartType : '${q.dartType}?';
          buffer.writeln('    $req$qType ${q.dartName},');
        }
        if (op.bodyType != null) {
          buffer.writeln('    required ${op.bodyType} body,');
        }
        buffer.writeln('    Map<String, String>? headers,');
        buffer.write('  }');
      } else {
        buffer.write('{Map<String, String>? headers}');
      }
      buffer.writeln(') async {');

      // Path interpolation
      var interpolatedPath = op.path;
      for (final p in op.pathParams) {
        interpolatedPath = interpolatedPath.replaceAll(
          '{${p.wireName}}',
          '\${Uri.encodeComponent(${p.dartName}.toString())}',
        );
      }

      if (op.queryParams.isNotEmpty) {
        buffer.writeln('    final query = <String, dynamic>{');
        for (final q in op.queryParams) {
          if (q.isRequired) {
            buffer.writeln(
              '      ${_quote(q.wireName)}: ${_queryValueExpr(q.dartName, q.isList, isRequired: true)},',
            );
          } else {
            buffer.writeln(
              '      if (${q.dartName} != null) ${_quote(q.wireName)}: ${_queryValueExpr(q.dartName, q.isList, isRequired: false)},',
            );
          }
        }
        buffer.writeln('    };');
      }

      final bodyArg = op.bodyType == null
          ? 'null'
          : (models.containsKey(op.bodyType) ? 'body.toJson()' : 'body');

      buffer.writeln('''
    final response = await _send(
      method: ${_quote(op.httpMethod)},
      path: ${_quoteRawTemplate(interpolatedPath)},${op.queryParams.isNotEmpty ? '\n      queryParameters: query,' : ''}${op.bodyType != null ? '\n      body: $bodyArg,' : ''}
      requiresAuth: ${op.requiresAuth},
      headers: headers,
    );''');

      switch (op.returnKind) {
        case _ReturnDecodeKind.voidReturn:
          buffer.writeln('    if (response.body.isEmpty) {');
          buffer.writeln('      return;');
          buffer.writeln('    }');
        case _ReturnDecodeKind.model:
          buffer.writeln(
            '    return ${op.returnModelClass}.fromJson(jsonDecode(response.body) as Map<String, dynamic>);',
          );
        case _ReturnDecodeKind.modelList:
          buffer.writeln(
            '    final list = jsonDecode(response.body) as List<dynamic>;',
          );
          buffer.writeln(
            '    return list.map((dynamic e) => ${op.returnModelClass}.fromJson(e as Map<String, dynamic>)).toList();',
          );
        case _ReturnDecodeKind.jsonMap:
          buffer.writeln(
            '    return jsonDecode(response.body) as Map<String, dynamic>;',
          );
        case _ReturnDecodeKind.dynamicList:
          buffer.writeln(
            '    return jsonDecode(response.body) as List<dynamic>;',
          );
        case _ReturnDecodeKind.primitive:
          final castType = op.returnType;
          if (castType == 'int') {
            buffer.writeln(
                '    return (jsonDecode(response.body) as num).toInt();');
          } else if (castType == 'double') {
            buffer.writeln(
                '    return (jsonDecode(response.body) as num).toDouble();');
          } else {
            buffer
                .writeln('    return jsonDecode(response.body) as $castType;');
          }
      }

      buffer.writeln('  }');
      buffer.writeln();
    }

    buffer.writeln(r'''
  Future<ZestHttpResponse> _send({
    required String method,
    required String path,
    Map<String, dynamic>? queryParameters,
    Object? body,
    bool requiresAuth = false,
    Map<String, String>? headers,
  }) async {
    final uri = _buildUri(path, queryParameters);
    final mergedHeaders = <String, String>{
      'Accept': 'application/json',
      ..._defaultHeaders,
      if (headers != null) ...headers,
    };

    final provider = tokenProvider;
    if (provider != null && !mergedHeaders.containsKey('Authorization')) {
      final token = await provider();
      if (token != null && token.isNotEmpty) {
        mergedHeaders['Authorization'] = 'Bearer $token';
      }
    }

    String? encodedBody;
    if (body != null) {
      mergedHeaders.putIfAbsent(
        'Content-Type',
        () => 'application/json; charset=utf-8',
      );
      encodedBody = jsonEncode(body);
    }

    final response = await _transport.send(
      ZestHttpRequest(
        method: method,
        uri: uri,
        headers: mergedHeaders,
        body: encodedBody,
      ),
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ZestApiException.fromResponse(response.statusCode, response.body);
    }
    return response;
  }

  Uri _buildUri(String path, Map<String, dynamic>? queryParameters) {
    final base = Uri.parse('$_baseUrl$path');
    if (queryParameters == null || queryParameters.isEmpty) {
      return base;
    }
    return base.replace(
      queryParameters: <String, dynamic>{
        ...base.queryParametersAll,
        ...queryParameters,
      },
    );
  }

  /// Releases underlying transport resources.
  void close() {
    _transport.close();
  }
}''');

    return buffer.toString();
  }

  String _renderBarrelFile({
    required FlutterSdkConfig cfg,
    required String clientFileName,
    required Map<String, _SdkModelDef> models,
    required List<String> sortedModelNames,
  }) {
    final buffer = StringBuffer()
      ..writeln(
          '/// Auto-generated Flutter/Dart client SDK for ${cfg.packageName}.')
      ..writeln('library;')
      ..writeln()
      ..writeln("export 'src/client/$clientFileName.dart';")
      ..writeln("export 'src/core/api_types.dart';");
    for (final name in sortedModelNames) {
      buffer.writeln("export 'src/models/${models[name]!.fileName}.dart';");
    }
    return buffer.toString();
  }

  static String _resolveBaseUrl(
    Map<String, dynamic> openApiSpec,
    String fallback,
  ) {
    final servers = _asDynamicList(openApiSpec['servers']);
    for (final entry in servers) {
      final map = _asStringMap(entry);
      final url = map['url'];
      if (url is String && url.isNotEmpty) {
        return url;
      }
    }
    return fallback;
  }

  static Map<String, Map<String, dynamic>> _extractComponentSchemas(
    Map<String, dynamic> openApiSpec,
  ) {
    final components = _asStringMap(openApiSpec['components']);
    final rawSchemas = _asStringMap(components['schemas']);
    return <String, Map<String, dynamic>>{
      for (final entry in rawSchemas.entries)
        entry.key: _asStringMap(entry.value),
    };
  }

  static Map<String, dynamic>? _extractJsonContentSchema(
    Map<String, dynamic> section,
  ) {
    final content = _asStringMap(section['content']);
    final jsonMedia = _asStringMap(content['application/json']);
    final rawSchema = jsonMedia['schema'];
    if (rawSchema is Map<String, dynamic>) {
      return rawSchema;
    }
    return null;
  }

  static (String, bool) _scalarOrListDartType(Map<String, dynamic> schema) {
    final type = schema['type'] as String? ?? 'string';
    final format = schema['format'] as String?;
    if (type == 'array') {
      final items = _asStringMap(schema['items']);
      final (itemType, _) = _scalarOrListDartType(items);
      return ('List<$itemType>', true);
    }
    if (type == 'string' && format == 'date-time') {
      return ('DateTime', false);
    }
    return switch (type) {
      'integer' => ('int', false),
      'number' => ('double', false),
      'boolean' => ('bool', false),
      'object' => ('Map<String, dynamic>', false),
      _ => ('String', false),
    };
  }

  static String _queryValueExpr(
    String dartName,
    bool isList, {
    required bool isRequired,
  }) {
    if (isList) {
      return '$dartName.map((Object? e) => e.toString()).toList()';
    }
    return '$dartName.toString()';
  }

  static String _extractRefName(String ref) {
    const prefix = '#/components/schemas/';
    if (ref.startsWith(prefix)) {
      return ref.substring(prefix.length);
    }
    final slashIdx = ref.lastIndexOf('/');
    return slashIdx >= 0 ? ref.substring(slashIdx + 1) : ref;
  }

  static Map<String, dynamic> _asStringMap(Object? value) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map<dynamic, dynamic>) {
      return value.map(
        (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
      );
    }
    return const <String, dynamic>{};
  }

  static List<dynamic> _asDynamicList(Object? value) {
    return value is List<dynamic> ? value : const <dynamic>[];
  }

  static String _toUpperCamel(String input) {
    final parts = input
        .split(RegExp(r'[^a-zA-Z0-9]+'))
        .where((String s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) {
      return 'GeneratedModel';
    }
    final buffer = StringBuffer();
    for (final part in parts) {
      buffer
        ..write(part[0].toUpperCase())
        ..write(part.substring(1));
    }
    var result = buffer.toString();
    if (RegExp(r'^[0-9]').hasMatch(result)) {
      result = 'Model$result';
    }
    return result;
  }

  static String _toLowerCamel(String input) {
    final upper = _toUpperCamel(input);
    var result = '${upper[0].toLowerCase()}${upper.substring(1)}';
    if (_dartReservedWords.contains(result)) {
      result = '${result}Value';
    }
    return result;
  }

  static String _toSnakeCase(String input) {
    final withUnderscores = input
        .replaceAllMapped(
          RegExp(r'([a-z0-9])([A-Z])'),
          (Match m) => '${m[1]}_${m[2]}',
        )
        .replaceAll(RegExp(r'[^a-zA-Z0-9]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '')
        .toLowerCase();
    return withUnderscores.isEmpty ? 'item' : withUnderscores;
  }

  static String _allocateUniqueDartName(String raw, Set<String> used) {
    final base = _toLowerCamel(raw);
    if (used.add(base)) {
      return base;
    }
    var idx = 2;
    while (!used.add('$base$idx')) {
      idx++;
    }
    return '$base$idx';
  }

  static String _quote(String value) {
    final escaped = value
        .replaceAll(r'\', r'\\')
        .replaceAll("'", r"\'")
        .replaceAll(r'$', r'\$');
    return "'$escaped'";
  }

  static String _quoteRawTemplate(String value) {
    final escaped = value.replaceAll("'", r"\'");
    return "'$escaped'";
  }
}

final class _ResolvedTypeInfo {
  const _ResolvedTypeInfo({
    required this.baseType,
    required this.isRequired,
    required this.fromJsonBuilder,
    required this.toJsonBuilder,
  });

  final String baseType;
  final bool isRequired;
  final String Function(String key) fromJsonBuilder;
  final String Function(String dartName) toJsonBuilder;

  String get dartType =>
      isRequired || baseType.endsWith('?') ? baseType : '$baseType?';

  String fromJsonExpr(String jsonKey) => fromJsonBuilder(jsonKey);
  String toJsonExpr(String dartName) => toJsonBuilder(dartName);
}

final class _ArrayItemInfo {
  const _ArrayItemInfo({
    required this.baseType,
    required this.itemFromDynamic,
    this.itemToJson,
  });

  final String baseType;
  final String Function(String varName) itemFromDynamic;
  final String Function(String varName)? itemToJson;
}
