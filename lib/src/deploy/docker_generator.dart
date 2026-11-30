import 'package:meta/meta.dart';

/// Configuration options controlling multi-stage `Dockerfile`,
/// `docker-compose.yml`, and `.dockerignore` generation.
@immutable
class DockerConfig {
  /// Creates a [DockerConfig].
  DockerConfig({
    this.appName = 'zest_app',
    this.dartImageTag = '3.5-sdk',
    this.runtimeImage = 'debian:bookworm-slim',
    this.entrypoint = 'bin/server.dart',
    this.port = 8080,
    this.healthCheckPath = '/health',
    this.includePostgres = false,
    this.includeRedis = false,
    this.postgresImage = 'postgres:16-alpine',
    this.redisImage = 'redis:7-alpine',
    this.nonRootUser = 'zest',
  }) {
    RangeError.checkValueInInterval(port, 1, 65535, 'port');
    if (appName.trim().isEmpty) {
      throw ArgumentError.value(appName, 'appName', 'appName cannot be empty.');
    }
    if (entrypoint.trim().isEmpty) {
      throw ArgumentError.value(
        entrypoint,
        'entrypoint',
        'entrypoint cannot be empty.',
      );
    }
  }

  /// Service/database default name prefix.
  final String appName;

  /// Official Dart builder image tag (`dart:<tag>`).
  final String dartImageTag;

  /// Minimal base image for runtime stage (shared `/runtime/` libs copied from
  /// the Dart builder stage).
  final String runtimeImage;

  /// Server entrypoint compiled with `dart compile exe`.
  final String entrypoint;

  /// Exposed container listening port (`PORT`).
  final int port;

  /// HTTP path polled by `docker-compose.yml` healthcheck.
  final String healthCheckPath;

  /// Whether to add a `postgres` service with named volume & healthcheck.
  final bool includePostgres;

  /// Whether to add a `redis` service with named volume & healthcheck.
  final bool includeRedis;

  /// Docker image for Postgres when [includePostgres] is `true`.
  final String postgresImage;

  /// Docker image for Redis when [includeRedis] is `true`.
  final String redisImage;

  /// Non-root Linux user created inside the runtime container.
  final String nonRootUser;
}

/// Generated container artifacts returned by [DockerGenerator.generate].
@immutable
class GeneratedDockerFiles {
  /// Creates a [GeneratedDockerFiles] bundle.
  const GeneratedDockerFiles({
    required this.dockerfile,
    required this.dockerCompose,
    required this.dockerignore,
  });

  /// Multi-stage AOT `Dockerfile`.
  final String dockerfile;

  /// Production `docker-compose.yml`.
  final String dockerCompose;

  /// `.dockerignore` excluding dev/test artifacts from the Docker build context.
  final String dockerignore;

  /// Returns an unmodifiable filename-to-content map (`Dockerfile`,
  /// `docker-compose.yml`, `.dockerignore`).
  Map<String, String> toMap() =>
      Map<String, String>.unmodifiable(<String, String>{
        'Dockerfile': dockerfile,
        'docker-compose.yml': dockerCompose,
        '.dockerignore': dockerignore,
      });
}

/// Production Docker deployment artifact generator producing slim multi-stage
/// AOT `Dockerfile`s, `docker-compose.yml`, and `.dockerignore`.
class DockerGenerator {
  /// Creates a [DockerGenerator].
  DockerGenerator({
    DockerConfig? config,
  }) : _config = config;

  final DockerConfig? _config;

  /// Active generator configuration.
  DockerConfig get config => _config ?? DockerConfig();

  /// Generates all deployment files (`Dockerfile`, `docker-compose.yml`, and
  /// `.dockerignore`).
  GeneratedDockerFiles generate([DockerConfig? overrideConfig]) {
    final cfg = overrideConfig ?? config;
    return GeneratedDockerFiles(
      dockerfile: generateDockerfile(cfg),
      dockerCompose: generateDockerCompose(cfg),
      dockerignore: generateDockerignore(),
    );
  }

  /// Generates a multi-stage AOT `Dockerfile` with a non-root runtime user and
  /// exec-form `CMD` so `SIGTERM` reaches Zest's graceful shutdown directly.
  String generateDockerfile([DockerConfig? overrideConfig]) {
    final cfg = overrideConfig ?? config;
    final user = cfg.nonRootUser;
    final isAlpine = cfg.runtimeImage.toLowerCase().contains('alpine');
    final createUserCmd = isAlpine
        ? 'RUN addgroup -S $user && adduser -S -G $user $user'
        : 'RUN groupadd --system $user && useradd --system --gid $user --create-home $user';

    return '''
# syntax=docker/dockerfile:1

# Stage 1: Resolve dependencies and compile standalone native AOT binary
FROM dart:${cfg.dartImageTag} AS build
WORKDIR /app

# Cache pub dependencies before copying application sources
COPY pubspec.* ./
RUN dart pub get

COPY . .
RUN dart pub get --offline
RUN dart compile exe ${cfg.entrypoint} -o /app/server

# Stage 2: Minimal non-root runtime container
FROM ${cfg.runtimeImage} AS runtime

$createUserCmd

# Copy Dart runtime shared libraries required by AOT binaries
COPY --from=build /runtime/ /
COPY --from=build --chown=$user:$user /app/server /app/server

USER $user
WORKDIR /app

ENV PORT=${cfg.port}
ENV ZEST_ENV=prod

EXPOSE ${cfg.port}

# Exec form runs /app/server as PID 1 so SIGTERM triggers graceful shutdown
CMD ["/app/server"]
''';
  }

  /// Generates a production `docker-compose.yml` with healthchecks and optional
  /// PostgreSQL and Redis sidecar services.
  String generateDockerCompose([DockerConfig? overrideConfig]) {
    final cfg = overrideConfig ?? config;
    final buffer = StringBuffer()
      ..writeln('services:')
      ..writeln('  app:')
      ..writeln('    build:')
      ..writeln('      context: .')
      ..writeln('      dockerfile: Dockerfile')
      ..writeln('    ports:')
      ..writeln('      - "\${PORT:-${cfg.port}}:${cfg.port}"')
      ..writeln('    env_file:')
      ..writeln('      - path: .env')
      ..writeln('        required: false')
      ..writeln('    environment:')
      ..writeln('      PORT: "${cfg.port}"')
      ..writeln('      ZEST_ENV: "\${ZEST_ENV:-prod}"');

    if (cfg.includePostgres) {
      buffer.writeln(
        '      DATABASE_URL: "postgres://postgres:postgres@postgres:5432/${cfg.appName}"',
      );
    }
    if (cfg.includeRedis) {
      buffer.writeln('      REDIS_URL: "redis://redis:6379"');
    }

    if (cfg.includePostgres || cfg.includeRedis) {
      buffer.writeln('    depends_on:');
      if (cfg.includePostgres) {
        buffer
          ..writeln('      postgres:')
          ..writeln('        condition: service_healthy');
      }
      if (cfg.includeRedis) {
        buffer
          ..writeln('      redis:')
          ..writeln('        condition: service_healthy');
      }
    }

    buffer
      ..writeln('    healthcheck:')
      ..writeln(
        '      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:${cfg.port}${cfg.healthCheckPath} >/dev/null 2>&1 || curl -sf http://127.0.0.1:${cfg.port}${cfg.healthCheckPath} >/dev/null"]',
      )
      ..writeln('      interval: 15s')
      ..writeln('      timeout: 5s')
      ..writeln('      retries: 3')
      ..writeln('      start_period: 10s')
      ..writeln('    restart: unless-stopped');

    if (cfg.includePostgres) {
      buffer
        ..writeln()
        ..writeln('  postgres:')
        ..writeln('    image: ${cfg.postgresImage}')
        ..writeln('    environment:')
        ..writeln('      POSTGRES_USER: postgres')
        ..writeln('      POSTGRES_PASSWORD: postgres')
        ..writeln('      POSTGRES_DB: ${cfg.appName}')
        ..writeln('    ports:')
        ..writeln('      - "5432:5432"')
        ..writeln('    volumes:')
        ..writeln('      - postgres_data:/var/lib/postgresql/data')
        ..writeln('    healthcheck:')
        ..writeln('      test: ["CMD-SHELL", "pg_isready -U postgres"]')
        ..writeln('      interval: 10s')
        ..writeln('      timeout: 5s')
        ..writeln('      retries: 5')
        ..writeln('    restart: unless-stopped');
    }

    if (cfg.includeRedis) {
      buffer
        ..writeln()
        ..writeln('  redis:')
        ..writeln('    image: ${cfg.redisImage}')
        ..writeln('    ports:')
        ..writeln('      - "6379:6379"')
        ..writeln('    volumes:')
        ..writeln('      - redis_data:/data')
        ..writeln('    healthcheck:')
        ..writeln('      test: ["CMD", "redis-cli", "ping"]')
        ..writeln('      interval: 10s')
        ..writeln('      timeout: 3s')
        ..writeln('      retries: 5')
        ..writeln('    restart: unless-stopped');
    }

    if (cfg.includePostgres || cfg.includeRedis) {
      buffer
        ..writeln()
        ..writeln('volumes:');
      if (cfg.includePostgres) {
        buffer.writeln('  postgres_data:');
      }
      if (cfg.includeRedis) {
        buffer.writeln('  redis_data:');
      }
    }

    return buffer.toString();
  }

  /// Generates `.dockerignore` excluding local VCS, build, test, and env
  /// artifacts from the Docker build context.
  String generateDockerignore() {
    return '''
.git/
.gitignore
.dart_tool/
.packages
build/
coverage/
test/
*.log
.env
.env.*
!.env.example
.idea/
.vscode/
Dockerfile
docker-compose.yml
''';
  }
}
