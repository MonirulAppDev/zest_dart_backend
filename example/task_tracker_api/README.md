# Task Tracker Reference API (`package:zest`)

Complete production-grade reference backend showcasing all **Zest** framework capabilities in a cohesive app:

- **Config & Lifecycle:** `ZestConfig`, `ZestLifecycle`, graceful shutdown on `SIGINT`/`SIGTERM`
- **DI Scopes:** Singletons (`JwtService`, `ZestRepository`, `WebSocketRoomManager`, `SseBroadcaster`) + per-request scoped `RequestAuditContext`
- **Middleware Pipeline:** `recoverMiddleware`, `corsMiddleware`, `jsonLoggingMiddleware` (header redaction + `requestId`), `rateLimitMiddleware`
- **Validation & DTO Binding:** `ZestSchema`, `Rules`, `CreateTaskDto` via `req.bindBody<CreateTaskDto>()`
- **Auth & RBAC:** `PasswordHasher`, `JwtService`, `authMiddleware`, `requirePermissions`, `requireRoles`
- **Database & Migrations:** `InMemorySqlDriver`, `CreateTasksTableMigration`, `MigrationRunner`, `ZestRepository`
- **Concurrency, Cache & Resilience:** `IsolatePool` (`req.runHeavy`), `MemoryCache` (`req.getOrSetCache`), `RetryPolicy`, `CircuitBreaker`
- **Real-Time:** `app.ws('/ws/tasks')` room broadcasts + `app.get('/sse/tasks')` SSE stream
- **Observability & OpenAPI:** `/health`, `/ready`, `/metrics`, `/openapi.json`, `/docs`

---

## Run Locally

From the repository root:

```bash
dart run example/task_tracker_api/bin/server.dart
```

With hot-reload dev mode via the Zest CLI:

```bash
dart run bin/zest.dart serve --entry example/task_tracker_api/bin/server.dart --watch --port 8080
```

---

## Seeded Test Users

| Username | Password | Roles | Permissions |
| --- | --- | --- | --- |
| `alice` | `alice-pass` | `member` | `tasks:read`, `tasks:write` |
| `admin` | `admin-pass` | `admin`, `member` | `tasks:read`, `tasks:write`, `tasks:delete` |

---

## Quick Endpoint Walkthrough (`curl`)

```bash
# 1. Health & Readiness
curl http://localhost:8080/health
curl http://localhost:8080/ready

# 2. Login to obtain JWT accessToken
TOKEN=$(curl -s -X POST http://localhost:8080/auth/login \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"admin-pass"}' | jq -r .accessToken)

# 3. Create task (201 Created, caches invalidated, WS/SSE events published)
curl -X POST http://localhost:8080/api/v1/tasks \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"title":"Ship Zest v0.1","priority":5}'

# 4. List tasks (cached) & run IsolatePool report
curl -H "Authorization: Bearer $TOKEN" "http://localhost:8080/api/v1/tasks?limit=10"
curl -X POST -H "Authorization: Bearer $TOKEN" http://localhost:8080/api/v1/tasks/report

# 5. Live SSE stream & OpenAPI JSON
curl -N http://localhost:8080/sse/tasks
curl http://localhost:8080/openapi.json
```

---

## Generate Flutter Client SDK

While the server is running on port `8080`:

```bash
dart run bin/zest.dart sdk:flutter \
  --url http://localhost:8080/openapi.json \
  --out build/task_tracker_sdk \
  --package task_tracker_client \
  --client TaskTrackerApiClient
```

---

## Build Production Docker Image & Native AOT Binary

Generate container files (`Dockerfile`, `docker-compose.yml`, `.dockerignore`) or compile a standalone binary:

```bash
dart run bin/zest.dart init:docker --app task_tracker --entry example/task_tracker_api/bin/server.dart --postgres --redis
dart run bin/zest.dart build --entry example/task_tracker_api/bin/server.dart --output build/server
```
