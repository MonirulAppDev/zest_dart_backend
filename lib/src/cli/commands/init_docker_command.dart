import 'package:path/path.dart' as p;

import '../../deploy/docker_generator.dart';
import '../cli_runner.dart';

/// Generates production `Dockerfile`, `docker-compose.yml`, and `.dockerignore`
/// files in the current Zest project (`zest init:docker`).
class InitDockerCommand implements ZestCliCommand {
  @override
  String get name => 'init:docker';

  @override
  String get description =>
      'Generate multi-stage Dockerfile, docker-compose.yml, and .dockerignore.';

  @override
  String get usage => '''
Generate Docker deployment files for a Zest project.

Usage: zest init:docker [options]

Options:
      --app <name>        App/DB service name (default: directory basename)
  -e, --entry <path>      Dart server entrypoint (default: bin/server.dart)
  -p, --port <port>       Container listen port (default: 8080)
      --postgres          Include PostgreSQL service in docker-compose.yml
      --redis             Include Redis service in docker-compose.yml
  -f, --force             Overwrite existing Docker files
  -h, --help              Show usage information
''';

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'postgres', 'redis', 'force', 'help'},
      optionAliases: const <String, String>{
        'e': 'entry',
        'p': 'port',
        'f': 'force',
        'h': 'help',
      },
    );

    final defaultAppName = p.basename(context.workingDirectory);
    final appName = parsed.option('app') ??
        (defaultAppName.isEmpty ? 'zest_app' : defaultAppName);
    final entrypoint = parsed.option('entry') ?? 'bin/server.dart';
    final portRaw = parsed.option('port') ?? '8080';
    final port = int.tryParse(portRaw);
    if (port == null || port < 1 || port > 65535) {
      throw CliUsageException('Invalid port "$portRaw". Expected 1..65535.');
    }

    final files = DockerGenerator(
      config: DockerConfig(
        appName: appName,
        entrypoint: entrypoint,
        port: port,
        includePostgres: parsed.hasFlag('postgres'),
        includeRedis: parsed.hasFlag('redis'),
      ),
    ).generate().toMap();

    final force = parsed.hasFlag('force');
    for (final entry in files.entries) {
      await context.writeFileSafely(
        context.resolvePath(entry.key),
        entry.value,
        force: force,
      );
      context.writeln('Generated ${entry.key}');
    }
    return CliExitCode.success;
  }
}
