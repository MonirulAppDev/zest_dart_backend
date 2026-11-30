# Zest (`package:zest`)

A high-performance, zero-reflection, AOT-safe, batteries-included Dart backend framework (`Dart >= 3.5.0`).

## Features

- **Core & Lifecycle:** Layered `ZestConfig`, pre-computed `ZestException` hierarchy, and bounded graceful `ZestLifecycle` shutdown.
- **Zero-Reflection DI:** `O(1)` `Type`-keyed `ZestContainer` and isolated per-request `ZestScope` with `Disposable` / `AsyncDisposable` cleanup.
- **Fast HTTP & Middlewares:** Custom compressed Radix-Tree `ZestRouter` over `dart:io` `HttpServer` with onion middlewares (`recover`, `logging`, `cors`, `rateLimit`, `bodyLimit`, `fromShelfMiddleware`).
- **Validation & DTOs:** Declarative `ZestSchema` + `Rules`, `ZestModel` binding (`req.bindBody<T>()`, `req.validateQuery(...)`), and annotation codegen (`ZestDtoGenerator`).
- **Auth & Security:** Pure-Dart JWT (`HS256`/`RS256`/`ES256`), salted PBKDF2 `PasswordHasher`, Google & Apple OAuth/OIDC helpers, and RBAC (`requireRoles`, `requirePermissions`, `requirePolicy`).
- **Database ORM & Migrations:** SQL-injection-safe `QueryBuilder`, `ZestRepository<T, ID>`, `PostgresDialect`/`MySqlDialect`/`SqliteDialect`, `InMemorySqlDriver`, and versioned `MigrationRunner`.
- **Concurrency & Scheduling:** Persistent `IsolatePool` (`req.runHeavy(...)`) and POSIX `CronScheduler` with `JobOverlapPolicy`.
- **Cache & Resilience:** Stampede-safe `MemoryCache` / `CacheAdapter`, `RetryPolicy` (exponential backoff + jitter), and `CircuitBreaker`.
- **Real-Time:** First-class `app.ws(...)` WebSockets + `WebSocketRoomManager` and `SseBroadcaster` / `req.sse(...)` Server-Sent Events.
- **OpenAPI & Flutter SDK Gen:** Auto-generated OpenAPI 3.0.3 specs, built-in Swagger UI (`/docs`), and null-safe `FlutterSdkGenerator`.
- **CLI, Observability & Docker:** `zest` CLI (`create`, `make:*`, `serve --watch`, `build`, `sdk:flutter`, `init:docker`), `/health`, `/ready`, `/metrics`, `JsonLogger`, and multi-stage AOT `DockerGenerator`.

## Documentation & Reference App

- **[5-Minute Getting Started](docs/getting-started.md)**
- **[Architecture & Modules Guide](docs/architecture-and-modules.md)**
- **[Reference Production App (`example/task_tracker_api`)](example/task_tracker_api/README.md)**

## Verify Locally

```bash
dart pub get
dart analyze
dart test
```
