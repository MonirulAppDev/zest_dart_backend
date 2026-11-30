# Getting Started with Zest

**Zest** is a high-performance, zero-reflection, AOT-safe Dart backend framework (`Dart >= 3.5.0`) built with minimal runtime dependencies (`crypto`, `meta`, `path`).

---

## 1. Prerequisites

- **Dart SDK:** `>= 3.5.0`
- Zero reliance on `dart:mirrors` — every module compiles cleanly with `dart compile exe`.

---

## 2. Create a Project in Under 60 Seconds

Run the Zest CLI directly from the repository or after activating globally:

```bash
# Scaffold a production-ready project (with Dockerfile & docker-compose.yml)
dart run bin/zest.dart create hello_zest

cd hello_zest
dart pub get
```

Generated project layout:

```text
hello_zest/
├── .env.example
├── .dockerignore
├── .gitignore
├── Dockerfile
├── docker-compose.yml
├── analysis_options.yaml
├── pubspec.yaml
├── bin/
│   └── server.dart
├── lib/
│   ├── controllers/
│   │   └── home_controller.dart
│   └── models/
│       └── greeting_dto.dart
└── test/
    └── server_test.dart
```

---

## 3. Write Your First Server

```dart
import 'package:zest/zest.dart';

Future<void> main() async {
  final app = Zest(config: ZestConfig.load())
    ..use(recoverMiddleware())
    ..use(jsonLoggingMiddleware())
    ..use(corsMiddleware())
    ..enableHealthEndpoints()
    ..enableMetricsEndpoint()
    ..enableOpenApi(
      info: const OpenApiInfo(title: 'Hello Zest API', version: '1.0.0'),
    );

  app.get('/hello/:name', (ZestRequest req) {
    final name = req.param('name');
    return ZestResponse.json(<String, dynamic>{
      'message': 'Hello, $name!',
      'requestId': req.requestId,
    });
  }, summary: 'Greet user by name');

  await app.listen();
  await app.done;
}
```

Run it locally with auto-reload watching `lib/`, `bin/`, `config/`, and `.env`:

```bash
dart run bin/zest.dart serve --watch --port 8080
```

Visit:
- `http://localhost:8080/hello/zest`
- `http://localhost:8080/health` and `http://localhost:8080/ready`
- `http://localhost:8080/metrics`
- `http://localhost:8080/openapi.json` and `http://localhost:8080/docs`

---

## 4. Essential Zest CLI Commands

| Command | Description |
| --- | --- |
| `zest create <name> [--force]` | Scaffold a new backend project with Docker & OpenAPI wired |
| `zest make:controller <name>` | Generate a CRUD controller under `lib/controllers/` |
| `zest make:model <name>` | Generate a `ZestModel` DTO + `ZestSchema` under `lib/models/` |
| `zest make:migration <name>` | Generate a timestamped SQL `Migration` under `migrations/` |
| `zest serve [--watch] [--port 8080]` | Run local dev server with debounced auto-restart |
| `zest sdk:flutter [--url ...] [--out ...]` | Generate a typed Dart/Flutter client SDK from OpenAPI 3.0 |
| `zest init:docker [--postgres] [--redis]` | Generate multi-stage `Dockerfile`, `docker-compose.yml`, `.dockerignore` |
| `zest build [--target exe\|aot-snapshot]` | Compile standalone native AOT binary or snapshot |

---

## 5. Compile to a Native AOT Binary

```bash
dart run bin/zest.dart build --entry bin/server.dart --output build/server
./build/server
```
