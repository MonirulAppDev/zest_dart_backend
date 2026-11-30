# Zest Architecture & Modules Guide

All public Zest APIs are exported cleanly from `package:zest/zest.dart` (with programmatic CLI helpers also available via `package:zest/cli.dart`).

---

## 1. Configuration, Exceptions & Lifecycle Engine

- **`ZestConfig`**: Resolves layered immutable configuration in strict order: programmatic `overrides` → `environment` → `.env` file (`ZestConfig.load()`). Supports typed getters (`getString`, `getInt`, `getBool`, `getRequiredString`) and built-in properties (`host`, `port`, `env`, `isolates`, `shutdownTimeout`).
- **`ZestException` Hierarchy**: Pre-computed, immutable HTTP JSON payloads (`BadRequestException` `400`, `UnauthorizedException` `401`, `ForbiddenException` `403`, `NotFoundException` `404`, `ConflictException` `409`, `ValidationException` `422`, `TooManyRequestsException` `429`, `InternalServerException` `500`, `RetryExhaustedException` `503`, `CircuitOpenException` `503`).
- **`ZestLifecycle`**: Hooks initialize sequentially during `app.boot()` and shut down in reverse registration order during `app.shutdown()`, bounded strictly by `ZestConfig.shutdownTimeout`.

---

## 2. Zero-Reflection Dependency Injection

`ZestContainer` resolves dependencies in `O(1)` via `Type`-keyed lookups without `dart:mirrors`:

```dart
final container = ZestContainer()
  ..registerSingleton<Logger>(AppLogger())
  ..registerLazySingleton<JwtService>((ZestContainer c) => JwtService(config))
  ..registerFactory<RequestIdGen>((ZestContainer c) => RequestIdGen())
  ..registerScoped<AuditContext>((ZestScope scope) => AuditContext());
```

- Every incoming HTTP request spawns an isolated `ZestScope` (`req.scope`) and automatically disposes `Disposable` / `AsyncDisposable` scoped services after the response is sent.

---

## 3. High-Speed Radix-Tree Router & Middleware Pipeline

- **`ZestRouter`**: Compressed prefix tree supporting static prefixes, named params (`/users/:id`), catch-all wildcards (`/files/*path`), `405 Method Not Allowed` with `Allow` header, and nested route groups (`app.group(...)`).
- **Onion Middlewares (`ZestMiddleware`):**
  - `recoverMiddleware()`: Converts `ZestException` and unexpected errors into JSON responses.
  - `loggingMiddleware()` / `jsonLoggingMiddleware()`: Request timing, `requestId` correlation, header redaction.
  - `corsMiddleware()`: Configurable origins, methods, credentials, and `OPTIONS` preflight handling.
  - `rateLimitMiddleware()`: Sliding-window limiter emitting `X-RateLimit-*` headers and `429`.
  - `bodyLimitMiddleware(maxBytes)`: Rejects oversized bodies with `413 Payload Too Large`.
  - `fromShelfMiddleware(...)`: Lightweight bridge adapter for Shelf middlewares.

---

## 4. Schema Validation & Typed Request Binding

Use declarative `ZestSchema` + `Rules` (no codegen required) or `@ZestDto()` + `ZestDtoGenerator`:

```dart
final userSchema = ZestSchema(<String, List<FieldRule>>{
  'email': <FieldRule>[Rules.required(), Rules.email()],
  'age': <FieldRule>[Rules.isInt(), Rules.min(18), Rules.max(120)],
  'tags': <FieldRule>[Rules.listOf(<FieldRule>[Rules.isString()])],
});

app.post('/users', (ZestRequest req) async {
  final data = await req.validateBody(userSchema);
  return ZestResponse.json(data, statusCode: 201);
}, requestSchema: userSchema);
```

Or bind directly into a `ZestModel` DTO via `app.registerDto<CreateUserDto>(CreateUserDto.fromJson, schema: userSchema)` and `await req.bindBody<CreateUserDto>()`. Validation failures aggregate all field errors into a structured `422` `ValidationException`.

---

## 5. Authentication (JWT, OAuth & RBAC)

- **`JwtService`**: Supports `HS256`, `RS256`, and `ES256`, issuing access/refresh token pairs (`issueTokenPair`) and verifying `exp`, `nbf`, `iss`, `aud`, and signatures strictly without trusting unverified JOSE headers.
- **`PasswordHasher`**: Per-password random salt + constant-time PBKDF2 verification.
- **`GoogleOAuthProvider` & `AppleOAuthProvider`**: OIDC authorization URLs, code exchange, and strict JWKS-backed ID token validation.
- **RBAC Middlewares:** `authMiddleware(jwtService: jwt)` attaches `AuthPrincipal` (`req.requirePrincipal()`), enforced via `requireRoles([...])`, `requirePermissions([...])`, and `requirePolicy(...)`.

---

## 6. Database ORM, Query Builder & Migrations

Parameterized SQL across `PostgresDialect`, `MySqlDialect`, `SqliteDialect`, and `InMemorySqlDriver`:

```dart
final users = ZestRepository<User, int>(
  pool: db,
  table: 'users',
  primaryKey: 'id',
  fromRow: User.fromRow,
  toRow: (User u) => u.toRow(),
);

final active = await users.findAll(
  where: WhereClause.equals('active', true),
  orderBy: 'id',
  limit: 20,
);
```

- Transactional execution via `app.runInTransaction((SqlTransaction tx) async { ... })`.
- Versioned `Migration` & `MigrationRunner` with `migrateUp()`, `migrateDown()`, and `rollback()` history tracking.

---

## 7. Isolate Worker Pool & Cron Scheduler

- **`IsolatePool`**: Persistent worker isolates (`app.useIsolatePool()`), bounded FIFO queueing, per-task timeouts (`IsolateTaskTimeoutException`), and `req.runHeavy(topLevelFn, payload)` offloading.
- **`CronScheduler`**: 5-field cron schedules (`CronSchedule.parse('*/5 * * * *')`) and fixed intervals (`every(...)`) with `JobOverlapPolicy` (`skipIfRunning`, `queueSingle`, `allowConcurrent`) and lifecycle-managed shutdown.

---

## 8. Cache Layer, Retry Policy & Circuit Breaker

- **`MemoryCache` & `CacheAdapter`:** Bounded capacity (`maxEntries`) with LRU/FIFO eviction, TTL expiration, optional `CronScheduler`/timer cleanup, and `getOrSet<T>(key, loader)` stampede coalescing (`req.cache` / `req.getOrSetCache`).
- **`RetryPolicy`**: Exponential/linear/fixed backoff with bounded jitter (`jitterFactor`), `retryIf` predicate, and `RetryExhaustedException` (`503`).
- **`CircuitBreaker`**: `closed`, `open`, `halfOpen` transitions with `failureThreshold`, `successThresholdInHalfOpen`, `openDuration`, sliding `failureWindow`, fallback execution, and `CircuitOpenException` (`503`).

---

## 9. Real-Time WebSockets & Server-Sent Events

- **WebSockets:** `app.ws('/ws/:room', (ZestWebSocket socket, ZestRequest req) { ... })` upgrades HTTP requests via `WebSocketTransformer.upgrade` (rejecting non-upgrade HTTP requests with `426 Upgrade Required`), paired with `WebSocketRoomManager` for room broadcasts (`broadcastToRoom`, `broadcastAll`) and automatic disconnect cleanup.
- **SSE:** `SseEvent`, `req.sse(stream, keepAliveInterval: ...)`, `SseChannel`, and `SseBroadcaster` (`connect`, `publish`, `publishJson`, `closeAll`). Both WebSockets and SSE streams close cleanly during `app.shutdown()`.

---

## 10. OpenAPI 3.0.3 & Flutter Client SDK Generator

1. Annotate routes with optional `summary`, `tags`, `requestSchema`, `querySchema`, `responseSchema`, `requiresAuth`, and `roles`.
2. Call `app.enableOpenApi(specPath: '/openapi.json', docsPath: '/docs')`.
3. Generate a standalone Flutter/Dart client package programmatically or via CLI:

```dart
final doc = OpenApiGenerator.fromApp(
  app,
  info: const OpenApiInfo(title: 'My API', version: '1.0.0'),
).build();

final sdkFiles = const FlutterSdkGenerator(
  config: FlutterSdkConfig(
    packageName: 'my_api_client',
    clientClassName: 'MyApiClient',
  ),
).generateFilesFromDocument(doc);
```

Consuming the generated client in Flutter:

```dart
final client = MyApiClient(
  baseUrl: 'https://api.example.com',
  tokenProvider: () async => authStore.accessToken,
);

try {
  final created = await client.createTask(
    body: CreateTaskDto(title: 'Ship release', priority: 5),
  );
  print(created.id);
} on ZestApiException catch (e) {
  print('${e.statusCode} ${e.code}: ${e.fieldErrors}');
}
```

---

## 11. Observability & Production Deployment

- `app.enableHealthEndpoints()` exposes `/health` (liveness) and `/ready` (concurrent DB, cache, and custom `HealthCheck` probes with timeouts, returning `200` or `503`).
- `app.enableMetricsEndpoint()` exposes `/metrics` (`ZestMetrics`: request counts, errors, latency stats, status distribution).
- `jsonLoggingMiddleware()` emits single-line structured JSON logs with automatic header redaction (`authorization`, `cookie`, `x-api-key`).
- `DockerGenerator` generates multi-stage AOT `Dockerfile` (`dart compile exe` + non-root `zest` user), `docker-compose.yml` (with optional Postgres & Redis sidecars), and `.dockerignore`.
