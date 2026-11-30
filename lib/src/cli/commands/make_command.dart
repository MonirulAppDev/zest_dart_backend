import 'package:path/path.dart' as p;

import '../cli_runner.dart';

enum _MakeArtifactKind {
  controller,
  model,
  migration,
}

abstract class _BaseMakeCommand implements ZestCliCommand {
  _MakeArtifactKind get _kind;

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'force', 'help'},
      optionAliases: const <String, String>{'f': 'force', 'h': 'help'},
    );

    if (parsed.positional.isEmpty) {
      throw CliUsageException('Missing required <name>.\n$usage');
    }

    final rawName = parsed.positional.first;
    final force = parsed.hasFlag('force');
    final (relativePath, content) = _buildArtifact(rawName, context);
    final outputPath = context.resolvePath(relativePath);

    await context.writeFileSafely(outputPath, content, force: force);
    context.writeln('Generated $relativePath');
    return CliExitCode.success;
  }

  (String, String) _buildArtifact(String rawName, CliContext context) {
    switch (_kind) {
      case _MakeArtifactKind.controller:
        final snakeBase = CliNaming.stripSnakeSuffix(
          CliNaming.toSnakeCase(rawName),
          'controller',
        );
        final pascalBase = CliNaming.toPascalCase(snakeBase);
        final className = '${pascalBase}Controller';
        final resourcePath = '/${snakeBase}s';
        return (
          p.join('lib', 'controllers', '${snakeBase}_controller.dart'),
          '''
import 'package:zest/zest.dart';

/// HTTP controller for `$resourcePath` endpoints.
class $className {
  /// Mounts CRUD routes for [$className] onto [router].
  void registerRoutes(ZestRouter router) {
    router.group('$resourcePath', (ZestRouteGroup group) {
      group.get('/', index, summary: 'List ${snakeBase}s');
      group.get('/:id', show, summary: 'Fetch $snakeBase');
      group.post('/', create, summary: 'Create $snakeBase', successStatusCode: 201);
      group.put('/:id', update, summary: 'Update $snakeBase');
      group.delete('/:id', destroy, summary: 'Delete $snakeBase');
    }, tags: const <String>['$pascalBase']);
  }

  ZestResponse index(ZestRequest req) {
    return ZestResponse.json(<String, dynamic>{'items': const <Object>[]});
  }

  ZestResponse show(ZestRequest req) {
    return ZestResponse.json(<String, dynamic>{'id': req.param('id')});
  }

  Future<ZestResponse> create(ZestRequest req) async {
    final body = await req.readJsonObject();
    return ZestResponse.json(body, statusCode: 201);
  }

  Future<ZestResponse> update(ZestRequest req) async {
    final body = await req.readJsonObject();
    return ZestResponse.json(<String, dynamic>{
      'id': req.param('id'),
      ...body,
    });
  }

  ZestResponse destroy(ZestRequest req) {
    return ZestResponse.empty();
  }
}
''',
        );

      case _MakeArtifactKind.model:
        final snakeBase = CliNaming.stripSnakeSuffix(
          CliNaming.toSnakeCase(rawName),
          'model',
        );
        final className = CliNaming.toPascalCase(snakeBase);
        return (
          p.join('lib', 'models', '$snakeBase.dart'),
          '''
import 'package:zest/zest.dart';

/// Generated Zest model / DTO for `$snakeBase`.
class $className with ZestModel {
  const $className({
    required this.id,
    this.name,
  });

  /// Declarative validation schema for [$className].
  static final ZestSchema schema = ZestSchema(<String, List<FieldRule>>{
    'id': <FieldRule>[Rules.required(), Rules.isString()],
    'name': <FieldRule>[Rules.isString()],
  });

  factory $className.fromJson(Map<String, dynamic> json) {
    return $className(
      id: json['id'] as String,
      name: json['name'] as String?,
    );
  }

  final String id;
  final String? name;

  @override
  ValidationResult validate() => schema.validate(toJson());

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        if (name != null) 'name': name,
      };
}
''',
        );

      case _MakeArtifactKind.migration:
        final snakeName = CliNaming.toSnakeCase(rawName);
        final pascalName = CliNaming.toPascalCase(snakeName);
        final timestamp = _formatTimestamp(context.clock().toUtc());
        final migrationId = '${timestamp}_$snakeName';
        return (
          p.join('migrations', '$migrationId.dart'),
          '''
import 'package:zest/zest.dart';

/// Database migration `$migrationId`.
class ${pascalName}Migration implements Migration {
  @override
  String get id => '$migrationId';

  @override
  String get description => '$snakeName migration';

  @override
  Future<void> up(SqlConnection conn) async {
    await conn.execute(\'\'\'
-- Add forward SQL migration statements here.
SELECT 1;
\'\'\');
  }

  @override
  Future<void> down(SqlConnection conn) async {
    await conn.execute(\'\'\'
-- Add rollback SQL migration statements here.
SELECT 1;
\'\'\');
  }
}
''',
        );
    }
  }

  static String _formatTimestamp(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}'
        '${two(dt.month)}'
        '${two(dt.day)}'
        '${two(dt.hour)}'
        '${two(dt.minute)}'
        '${two(dt.second)}';
  }
}

/// Generates a starter CRUD controller (`zest make:controller <name>`).
class MakeControllerCommand extends _BaseMakeCommand {
  @override
  _MakeArtifactKind get _kind => _MakeArtifactKind.controller;

  @override
  String get name => 'make:controller';

  @override
  String get description =>
      'Generate a Zest controller under lib/controllers/.';

  @override
  String get usage => '''
Generate a Zest controller with starter CRUD route handlers.

Usage: zest make:controller <name> [options]

Options:
  -f, --force    Overwrite existing controller file
  -h, --help     Show usage information
''';
}

/// Generates a Zest DTO/model (`zest make:model <name>`).
class MakeModelCommand extends _BaseMakeCommand {
  @override
  _MakeArtifactKind get _kind => _MakeArtifactKind.model;

  @override
  String get name => 'make:model';

  @override
  String get description => 'Generate a Zest model/DTO under lib/models/.';

  @override
  String get usage => '''
Generate a Zest model with fromJson, toJson, and validation schema.

Usage: zest make:model <name> [options]

Options:
  -f, --force    Overwrite existing model file
  -h, --help     Show usage information
''';
}

/// Generates a timestamped database migration (`zest make:migration <name>`).
class MakeMigrationCommand extends _BaseMakeCommand {
  @override
  _MakeArtifactKind get _kind => _MakeArtifactKind.migration;

  @override
  String get name => 'make:migration';

  @override
  String get description =>
      'Generate a timestamped Zest database migration under migrations/.';

  @override
  String get usage => '''
Generate a timestamped Zest SQL migration skeleton.

Usage: zest make:migration <name> [options]

Options:
  -f, --force    Overwrite existing migration file
  -h, --help     Show usage information
''';
}
