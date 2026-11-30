import 'dart:io';

import 'package:path/path.dart' as p;

import '../../deploy/docker_generator.dart';
import '../cli_runner.dart';

/// Scaffolds a ready-to-run Zest backend project (`zest create <project_name>`).
class CreateCommand implements ZestCliCommand {
  @override
  String get name => 'create';

  @override
  String get description =>
      'Scaffold a new Zest backend project (zest create <project_name>).';

  @override
  String get usage => '''
Create a new Zest backend project.

Usage: zest create <project_name> [options]

Options:
  -f, --force    Overwrite existing files in target directory
  -h, --help     Show usage information
''';

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'force', 'help'},
      optionAliases: const <String, String>{'f': 'force', 'h': 'help'},
    );

    if (parsed.positional.isEmpty) {
      throw const CliUsageException(
        'Missing required <project_name>.\nUsage: zest create <project_name>',
      );
    }

    final projectName = parsed.positional.first.trim();
    if (!CliNaming.isValidPackageName(projectName)) {
      throw CliUsageException(
        'Invalid project name "$projectName". Package names must be snake_case '
        '(lowercase letters, digits, underscores, starting with a letter, '
        'and not a Dart keyword).',
      );
    }

    final force = parsed.hasFlag('force');
    final projectDirPath = context.resolvePath(projectName);
    final projectDir = Directory(projectDirPath);

    if (await projectDir.exists() && !force) {
      final hasEntries =
          await projectDir.list(followLinks: false).isEmpty == false;
      if (hasEntries) {
        throw CliUsageException(
          'Directory "$projectName" already exists and is not empty. '
          'Pass --force to overwrite.',
          exitCode: CliExitCode.softwareError,
        );
      }
    }

    await projectDir.create(recursive: true);
    await Directory(p.join(projectDirPath, 'lib', 'controllers'))
        .create(recursive: true);
    await Directory(p.join(projectDirPath, 'lib', 'models'))
        .create(recursive: true);

    final files = _buildProjectFiles(projectName);
    for (final entry in files.entries) {
      await context.writeFileSafely(
        p.join(projectDirPath, entry.key),
        entry.value,
        force: force,
      );
    }

    context.writeln('Created Zest project "$projectName" at $projectDirPath');
    context.writeln('');
    context.writeln('Next steps:');
    context.writeln('  cd $projectName');
    context.writeln('  dart pub get');
    context.writeln('  zest serve --watch');
    return CliExitCode.success;
  }

  static Map<String, String> _buildProjectFiles(String projectName) {
    final dockerFiles =
        DockerGenerator(config: DockerConfig(appName: projectName))
            .generate()
            .toMap();

    return <String, String>{
      ...dockerFiles,
      'pubspec.yaml': '''
name: $projectName
description: A Zest backend API service.
version: 0.1.0
publish_to: none

environment:
  sdk: ^3.5.0

dependencies:
  zest: ^${ZestCliRunner.cliVersion}

dev_dependencies:
  lints: ^5.0.0
  test: ^1.25.0
''',
      'analysis_options.yaml': '''
include: package:lints/recommended.yaml

analyzer:
  language:
    strict-casts: true
    strict-inference: true
    strict-raw-types: true
''',
      '.env.example': '''
HOST=0.0.0.0
PORT=8080
ZEST_ENV=dev
SHUTDOWN_TIMEOUT_MS=10000
''',
      '.gitignore': '''
.dart_tool/
.packages
build/
.env
coverage/
''',
      'bin/server.dart': '''
import 'package:zest/zest.dart';

import '../lib/controllers/home_controller.dart';

Future<void> main() async {
  final config = ZestConfig.load();
  final app = Zest(config: config)
    ..use(recoverMiddleware())
    ..use(jsonLoggingMiddleware())
    ..use(corsMiddleware())
    ..enableHealthEndpoints()
    ..enableMetricsEndpoint()
    ..enableOpenApi(
      info: const OpenApiInfo(title: '$projectName', version: '0.1.0'),
    );

  HomeController().registerRoutes(app.router);

  await app.listen();
  await app.done;
}
''',
      'lib/controllers/home_controller.dart': '''
import 'package:zest/zest.dart';

import '../models/greeting_dto.dart';

/// Starter controller exposing health and greeting endpoints.
class HomeController {
  /// Registers routes onto [router].
  void registerRoutes(ZestRouter router) {
    router.get(
      '/health',
      health,
      summary: 'Health check',
      tags: const <String>['System'],
    );

    router.get(
      '/hello/:name',
      hello,
      summary: 'Greet caller',
      tags: const <String>['Greetings'],
    );
  }

  ZestResponse health(ZestRequest req) {
    return ZestResponse.json(<String, dynamic>{'status': 'ok'});
  }

  ZestResponse hello(ZestRequest req) {
    final name = req.param('name');
    final dto = GreetingDto(message: 'Hello, \$name!');
    return ZestResponse.json(dto);
  }
}
''',
      'lib/models/greeting_dto.dart': '''
import 'package:zest/zest.dart';

/// Starter greeting response DTO.
class GreetingDto with ZestModel {
  const GreetingDto({required this.message});

  factory GreetingDto.fromJson(Map<String, dynamic> json) {
    return GreetingDto(message: json['message'] as String);
  }

  final String message;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'message': message};
}
''',
      'test/server_test.dart': '''
import 'package:test/test.dart';
import 'package:zest/zest.dart';

import '../lib/controllers/home_controller.dart';

void main() {
  test('registers health and greeting routes', () {
    final router = ZestRouter();
    HomeController().registerRoutes(router);

    expect(router.match('GET', '/health'), isA<RouteMatched>());
    expect(router.match('GET', '/hello/zest'), isA<RouteMatched>());
  });
}
''',
    };
  }
}
