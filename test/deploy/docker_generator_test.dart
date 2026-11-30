import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('DockerGenerator artifacts', () {
    test(
        'generates multi-stage AOT Dockerfile, dockerignore, and minimal compose',
        () {
      final generator = DockerGenerator(
        config: DockerConfig(
          appName: 'orders_api',
          dartImageTag: '3.5-sdk',
          entrypoint: 'bin/orders.dart',
          port: 9000,
        ),
      );

      final files = generator.generate();
      final map = files.toMap();
      expect(
        map.keys,
        unorderedEquals(
            <String>['Dockerfile', 'docker-compose.yml', '.dockerignore']),
      );

      expect(files.dockerfile, contains('FROM dart:3.5-sdk AS build'));
      expect(files.dockerfile, contains('RUN dart pub get --offline'));
      expect(
        files.dockerfile,
        contains('RUN dart compile exe bin/orders.dart -o /app/server'),
      );
      expect(
          files.dockerfile, contains('FROM debian:bookworm-slim AS runtime'));
      expect(files.dockerfile, contains('useradd --system --gid zest'));
      expect(files.dockerfile, contains('COPY --from=build /runtime/ /'));
      expect(files.dockerfile, contains('USER zest'));
      expect(files.dockerfile, contains('ENV PORT=9000'));
      expect(files.dockerfile, contains('EXPOSE 9000'));
      expect(files.dockerfile, contains('CMD ["/app/server"]'));

      expect(files.dockerCompose, contains('build:'));
      expect(files.dockerCompose, contains(r'${PORT:-9000}:9000'));
      expect(files.dockerCompose, contains('/health'));
      expect(files.dockerCompose, contains('restart: unless-stopped'));
      expect(files.dockerCompose, isNot(contains('postgres:')));
      expect(files.dockerCompose, isNot(contains('redis:')));

      expect(files.dockerignore, contains('.git/'));
      expect(files.dockerignore, contains('.dart_tool/'));
      expect(files.dockerignore, contains('build/'));
      expect(files.dockerignore, contains('.env'));
      expect(files.dockerignore, contains('*.log'));
      expect(files.dockerignore, contains('test/'));
    });

    test(
        'includes optional postgres and redis services with volumes and alpine support',
        () {
      final generator = DockerGenerator(
        config: DockerConfig(
          appName: 'fleet_api',
          runtimeImage: 'alpine:3.20',
          includePostgres: true,
          includeRedis: true,
        ),
      );

      final files = generator.generate();
      expect(files.dockerfile, contains('FROM alpine:3.20 AS runtime'));
      expect(files.dockerfile,
          contains('addgroup -S zest && adduser -S -G zest zest'));

      expect(files.dockerCompose, contains('postgres:'));
      expect(files.dockerCompose, contains('POSTGRES_DB: fleet_api'));
      expect(files.dockerCompose, contains('pg_isready'));
      expect(files.dockerCompose, contains('redis:'));
      expect(files.dockerCompose, contains('redis-cli'));
      expect(files.dockerCompose, contains('postgres_data:'));
      expect(files.dockerCompose, contains('redis_data:'));
      expect(files.dockerCompose, contains('condition: service_healthy'));
    });
  });

  group('CLI Docker scaffolding integration', () {
    test('zest init:docker writes Docker files and respects --force', () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_docker_cli_');
      addTearDown(() => tempDir.delete(recursive: true));

      final out = StringBuffer();
      final err = StringBuffer();
      final runner = ZestCliRunner(
        context: CliContext(
          workingDirectory: tempDir.path,
          stdoutSink: out,
          stderrSink: err,
        ),
      );

      final code = await runner.run(<String>[
        'init:docker',
        '--app',
        'billing_svc',
        '--port',
        '8085',
        '--postgres',
        '--redis',
      ]);
      expect(code, equals(0), reason: err.toString());

      final compose =
          File(p.join(tempDir.path, 'docker-compose.yml')).readAsStringSync();
      expect(compose, contains(r'${PORT:-8085}:8085'));
      expect(compose, contains('POSTGRES_DB: billing_svc'));
      expect(compose, contains('redis:'));
      expect(
        File(p.join(tempDir.path, 'Dockerfile')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(tempDir.path, '.dockerignore')).existsSync(),
        isTrue,
      );

      // Re-running without --force fails safely.
      final dupCode = await runner.run(<String>['init:docker']);
      expect(dupCode, isNonZero);

      // Re-running with --force overwrites cleanly.
      final forceCode = await runner.run(<String>['init:docker', '--force']);
      expect(forceCode, equals(0));
    });

    test(
        'zest create scaffolds Dockerfile, docker-compose.yml, and .dockerignore',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('zest_create_docker_');
      addTearDown(() => tempDir.delete(recursive: true));

      final out = StringBuffer();
      final err = StringBuffer();
      final runner = ZestCliRunner(
        context: CliContext(
          workingDirectory: tempDir.path,
          stdoutSink: out,
          stderrSink: err,
        ),
      );

      final code = await runner.run(<String>['create', 'starter_app']);
      expect(code, equals(0), reason: err.toString());

      final projectDir = p.join(tempDir.path, 'starter_app');
      expect(File(p.join(projectDir, 'Dockerfile')).existsSync(), isTrue);
      expect(
        File(p.join(projectDir, 'docker-compose.yml')).existsSync(),
        isTrue,
      );
      expect(File(p.join(projectDir, '.dockerignore')).existsSync(), isTrue);
    });
  });
}
