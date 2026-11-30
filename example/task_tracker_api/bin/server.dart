import 'dart:async';

import 'package:zest/zest.dart';

/// Top-level isolate-sendable analytics computation offloaded to [IsolatePool].
Map<String, dynamic> computeTaskReport(List<Map<String, dynamic>> tasks) {
  var total = 0;
  var openCount = 0;
  var doneCount = 0;
  var totalPriorityWeight = 0;

  for (final task in tasks) {
    total++;
    final status = task['status'] as String? ?? 'open';
    if (status == 'done') {
      doneCount++;
    } else {
      openCount++;
    }
    final priority = (task['priority'] as num?)?.toInt() ?? 1;
    // Simulate CPU-bound work across scores cleanly.
    var weight = priority * 10;
    for (var i = 0; i < 50; i++) {
      weight += (i % 3);
    }
    totalPriorityWeight += weight;
  }

  return <String, dynamic>{
    'totalTasks': total,
    'openTasks': openCount,
    'completedTasks': doneCount,
    'completionRate':
        total == 0 ? 0.0 : double.parse((doneCount / total).toStringAsFixed(3)),
    'priorityScore': totalPriorityWeight,
  };
}

/// Request-scoped correlation metadata demonstrating [ZestScope] DI isolation.
class RequestAuditContext {
  /// Creates a [RequestAuditContext] scoped to one incoming HTTP request.
  RequestAuditContext(this.traceToken);

  /// Trace token unique to the current request scope.
  final String traceToken;
}

/// Persisted Task entity managed by [ZestRepository].
class TaskEntity implements ZestEntity<int>, ZestSerializable {
  /// Creates a [TaskEntity].
  const TaskEntity({
    this.id,
    required this.title,
    this.description,
    this.status = 'open',
    this.priority = 1,
    required this.ownerId,
    required this.createdAt,
  });

  /// Hydrates a [TaskEntity] from a database row map.
  factory TaskEntity.fromRow(Map<String, dynamic> row) {
    return TaskEntity(
      id: (row['id'] as num?)?.toInt(),
      title: row['title'] as String,
      description: row['description'] as String?,
      status: row['status'] as String? ?? 'open',
      priority: (row['priority'] as num?)?.toInt() ?? 1,
      ownerId: row['owner_id'] as String,
      createdAt: row['created_at'] as String,
    );
  }

  @override
  final int? id;

  /// Short task title.
  final String title;

  /// Optional task description.
  final String? description;

  /// Current status (`open` or `done`).
  final String status;

  /// Numeric priority (`1..5`).
  final int priority;

  /// Authenticated subject ID of creator.
  final String ownerId;

  /// Creation ISO-8601 UTC timestamp string.
  final String createdAt;

  /// Converts this entity into SQL column values.
  Map<String, dynamic> toRow() => <String, dynamic>{
        if (id != null) 'id': id,
        'title': title,
        if (description != null) 'description': description,
        'status': status,
        'priority': priority,
        'owner_id': ownerId,
        'created_at': createdAt,
      };

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'title': title,
        if (description != null) 'description': description,
        'status': status,
        'priority': priority,
        'ownerId': ownerId,
        'createdAt': createdAt,
      };
}

/// Database migration creating the `tasks` table.
class CreateTasksTableMigration implements Migration {
  @override
  String get id => '202611300001_create_tasks';

  @override
  String get description => 'Create tasks table for Task Tracker reference app';

  @override
  Future<void> up(SqlConnection conn) async {
    await conn.execute('''
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT NOT NULL,
  description TEXT,
  status TEXT NOT NULL,
  priority INTEGER NOT NULL,
  owner_id TEXT NOT NULL,
  created_at TEXT NOT NULL
)
''');
  }

  @override
  Future<void> down(SqlConnection conn) async {
    await conn.execute('DROP TABLE IF EXISTS tasks');
  }
}

/// Request DTO schema for login.
final ZestSchema loginSchema = ZestSchema(<String, List<FieldRule>>{
  'username': <FieldRule>[Rules.required(), Rules.isString()],
  'password': <FieldRule>[Rules.required(), Rules.isString()],
});

/// Request DTO schema for creating a task.
final ZestSchema createTaskSchema = ZestSchema(<String, List<FieldRule>>{
  'title': <FieldRule>[
    Rules.required(),
    Rules.isString(),
    Rules.minLength(2),
    Rules.maxLength(120),
  ],
  'description': <FieldRule>[Rules.isString(), Rules.maxLength(500)],
  'priority': <FieldRule>[Rules.isInt(), Rules.min(1), Rules.max(5)],
  'status': <FieldRule>[
    Rules.oneOf(<String>['open', 'done'])
  ],
});

/// Request DTO schema for updating a task.
final ZestSchema updateTaskSchema = ZestSchema(<String, List<FieldRule>>{
  'title': <FieldRule>[
    Rules.isString(),
    Rules.minLength(2),
    Rules.maxLength(120)
  ],
  'description': <FieldRule>[Rules.isString(), Rules.maxLength(500)],
  'priority': <FieldRule>[Rules.isInt(), Rules.min(1), Rules.max(5)],
  'status': <FieldRule>[
    Rules.oneOf(<String>['open', 'done'])
  ],
});

/// Query filter schema for listing tasks.
final ZestSchema listTasksQuerySchema = ZestSchema(<String, List<FieldRule>>{
  'status': <FieldRule>[
    Rules.oneOf(<String>['open', 'done'])
  ],
  'limit': <FieldRule>[Rules.isInt(), Rules.min(1), Rules.max(100)],
});

/// Typed DTO bound automatically via `req.bindBody<CreateTaskDto>()`.
class CreateTaskDto with ZestModel {
  /// Creates a [CreateTaskDto].
  const CreateTaskDto({
    required this.title,
    this.description,
    this.priority = 1,
    this.status = 'open',
  });

  /// Deserializes from validated JSON.
  factory CreateTaskDto.fromJson(Map<String, dynamic> json) {
    return CreateTaskDto(
      title: json['title'] as String,
      description: json['description'] as String?,
      priority: (json['priority'] as num?)?.toInt() ?? 1,
      status: json['status'] as String? ?? 'open',
    );
  }

  /// Task title.
  final String title;

  /// Optional task notes.
  final String? description;

  /// Priority level (`1..5`).
  final int priority;

  /// Initial status (`open` or `done`).
  final String status;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'title': title,
        if (description != null) 'description': description,
        'priority': priority,
        'status': status,
      };
}

/// Optional callback invoked when the app triggers downstream webhook delivery,
/// shielded by [RetryPolicy] and [CircuitBreaker].
typedef WebhookDispatcher = Future<void> Function(
  String event,
  Map<String, dynamic> payload,
);

final class _SeededUser {
  const _SeededUser({
    required this.id,
    required this.passwordHash,
    required this.roles,
    required this.permissions,
  });

  final String id;
  final String passwordHash;
  final List<String> roles;
  final List<String> permissions;
}

/// Builds and wires the complete Task Tracker Zest production reference app.
Future<Zest> createTaskTrackerApp({
  ZestConfig? config,
  String? jwtSecret,
  bool handleSignals = true,
  int rateLimitPerMinute = 120,
  StringSink? logSink,
  WebhookDispatcher? webhookDispatcher,
}) async {
  final effectiveConfig = config ?? ZestConfig.load();
  final secret = jwtSecret ??
      effectiveConfig.getString(
        'JWT_SECRET',
        defaultValue: 'zest-dev-super-secret-signing-key-32bytes!',
      )!;

  final db = InMemorySqlDriver();
  final migrationRunner = MigrationRunner(
    pool: db,
    migrations: <Migration>[CreateTasksTableMigration()],
  );
  await migrationRunner.migrateUp();

  final taskRepo = ZestRepository<TaskEntity, int>(
    pool: db,
    table: 'tasks',
    primaryKey: 'id',
    fromRow: TaskEntity.fromRow,
    toRow: (TaskEntity e) => e.toRow(),
  );

  final jwt = JwtService(
    JwtConfig.hs256(
      secret: secret,
      issuer: 'zest.task_tracker',
      audience: 'zest.clients',
    ),
  );
  final hasher = PasswordHasher();
  final seededUsers = <String, _SeededUser>{
    'alice': _SeededUser(
      id: 'user-alice',
      passwordHash: hasher.hash('alice-pass'),
      roles: const <String>['member'],
      permissions: const <String>['tasks:read', 'tasks:write'],
    ),
    'admin': _SeededUser(
      id: 'user-admin',
      passwordHash: hasher.hash('admin-pass'),
      roles: const <String>['admin', 'member'],
      permissions: const <String>[
        'tasks:read',
        'tasks:write',
        'tasks:delete',
      ],
    ),
  };

  final logger = JsonLogger(
    sink: logSink,
    serviceName: 'task-tracker-api',
  );
  final wsRooms = WebSocketRoomManager();
  final sseBroadcaster = SseBroadcaster(
    defaultRetry: const Duration(seconds: 3),
  );
  final retryPolicy = RetryPolicy(
    maxAttempts: 2,
    initialDelay: const Duration(milliseconds: 5),
  );
  final webhookBreaker = CircuitBreaker(
    name: 'task-webhooks',
    failureThreshold: 2,
    openDuration: const Duration(seconds: 15),
  );

  var traceSeq = 0;

  final app = Zest(
    config: effectiveConfig,
    handleSignals: handleSignals,
  )
    ..useDatabase(db)
    ..useMemoryCache(maxEntries: 500, defaultTtl: const Duration(minutes: 5))
    ..useIsolatePool(workerCount: 2)
    ..registerSingleton<JwtService>(jwt)
    ..registerSingleton<ZestRepository<TaskEntity, int>>(taskRepo)
    ..registerSingleton<WebSocketRoomManager>(wsRooms)
    ..registerSingleton<SseBroadcaster>(sseBroadcaster)
    ..registerSingleton<CircuitBreaker>(webhookBreaker)
    ..registerSingleton<JsonLogger>(logger)
    ..registerScoped<RequestAuditContext>(
      (ZestScope scope) => RequestAuditContext('trace-${++traceSeq}'),
    )
    ..registerDto<CreateTaskDto>(
      CreateTaskDto.fromJson,
      schema: createTaskSchema,
    )
    ..use(recoverMiddleware())
    ..use(corsMiddleware())
    ..use(jsonLoggingMiddleware(logger: logger, logHeaders: true))
    ..use(
      rateLimitMiddleware(
        maxRequests: rateLimitPerMinute,
        window: const Duration(minutes: 1),
      ),
    )
    ..enableHealthEndpoints()
    ..enableMetricsEndpoint()
    ..enableOpenApi(
      info: const OpenApiInfo(
        title: 'Zest Task Tracker API',
        version: '1.0.0',
        description:
            'Production reference backend built with Zest (Auth, RBAC, DI, '
            'ORM, IsolatePool, Cache, CircuitBreaker, WebSockets, SSE, OpenAPI).',
      ),
    );

  // Public auth endpoint issuing signed JWT access + refresh token pairs.
  app.post(
    '/auth/login',
    (ZestRequest req) async {
      final creds = await req.validateBody(loginSchema);
      final username = creds['username'] as String;
      final password = creds['password'] as String;

      final user = seededUsers[username];
      if (user == null || !hasher.verify(password, user.passwordHash)) {
        throw UnauthorizedException(
          message: 'Invalid username or password.',
          code: 'INVALID_CREDENTIALS',
        );
      }

      final pair = jwt.issueTokenPair(
        subject: user.id,
        roles: user.roles,
        permissions: user.permissions,
      );
      return ZestResponse.json(pair);
    },
    summary: 'Login and obtain JWT token pair',
    tags: const <String>['Auth'],
    requestSchema: loginSchema,
    requestSchemaName: 'LoginRequest',
    responseSchema: OpenApiSchemaDef.object(
      const <String, OpenApiSchemaDef>{
        'accessToken': OpenApiSchemaDef.string(),
        'refreshToken': OpenApiSchemaDef.string(),
        'tokenType': OpenApiSchemaDef.string(),
      },
      requiredFields: const <String>[
        'accessToken',
        'refreshToken',
        'tokenType'
      ],
    ),
    responseSchemaName: 'TokenPairResponse',
  );

  // Protected Task CRUD & Analytics routes.
  app.group(
    '/api/v1/tasks',
    tags: const <String>['Tasks'],
    requiresAuth: true,
    (ZestRouteGroup tasksGroup) {
      tasksGroup.use(authMiddleware(jwtService: jwt));

      tasksGroup.get(
        '/',
        (ZestRequest req) async {
          final query = req.validateQuery(listTasksQuerySchema);
          final statusFilter = query['status'] as String?;
          final limit = query['limit'] as int? ?? 50;

          final cacheKey = 'tasks:list:${statusFilter ?? 'all'}:$limit';
          final payload = await req.getOrSetCache<Map<String, dynamic>>(
            cacheKey,
            () async {
              final entities = await taskRepo.findAll(
                where: statusFilter == null
                    ? null
                    : WhereClause.equals('status', statusFilter),
                limit: limit,
                orderBy: 'id',
                descending: true,
              );
              return <String, dynamic>{
                'items': entities.map((TaskEntity e) => e.toJson()).toList(),
                'count': entities.length,
              };
            },
            ttl: const Duration(seconds: 30),
          );

          final audit = req.scope.get<RequestAuditContext>();
          return ZestResponse.json(payload)
              .setHeader('X-Trace-Token', audit.traceToken);
        },
        summary: 'List tasks with optional status & limit filters',
        querySchema: listTasksQuerySchema,
      );

      tasksGroup.post(
        '/',
        (ZestRequest req) async {
          final dto = await req.bindBody<CreateTaskDto>();
          final principal = req.requirePrincipal();

          final created = await taskRepo.insert(
            TaskEntity(
              title: dto.title,
              description: dto.description,
              status: dto.status,
              priority: dto.priority,
              ownerId: principal.id,
              createdAt: DateTime.now().toUtc().toIso8601String(),
            ),
          );

          await req.cache?.clear();

          final eventPayload = created.toJson();
          unawaited(
            wsRooms.broadcastToRoom('tasks', <String, dynamic>{
              'event': 'task.created',
              'data': eventPayload,
            }),
          );
          sseBroadcaster.publishJson(
            'task.created',
            eventPayload,
            id: '${created.id}',
          );

          var webhookDelivered = true;
          if (webhookDispatcher != null) {
            webhookDelivered = await webhookBreaker.execute<bool>(
              () => retryPolicy.execute<bool>(() async {
                await webhookDispatcher('task.created', eventPayload);
                return true;
              }),
              fallback: (_) => false,
            );
          }

          return ZestResponse.json(
            <String, dynamic>{
              ...eventPayload,
              'webhookDelivered': webhookDelivered,
            },
            statusCode: 201,
          );
        },
        middlewares: <ZestMiddleware>[
          requirePermissions(const <String>['tasks:write']),
        ],
        summary: 'Create a new task',
        requestSchema: createTaskSchema,
        requestSchemaName: 'CreateTaskInput',
        responseSchema: OpenApiSchemaDef.object(
          const <String, OpenApiSchemaDef>{
            'id': OpenApiSchemaDef.integer(),
            'title': OpenApiSchemaDef.string(),
            'status': OpenApiSchemaDef.string(),
            'priority': OpenApiSchemaDef.integer(),
            'ownerId': OpenApiSchemaDef.string(),
            'createdAt': OpenApiSchemaDef.string(),
          },
          requiredFields: const <String>['id', 'title', 'status', 'ownerId'],
        ),
        responseSchemaName: 'TaskDto',
        successStatusCode: 201,
      );

      tasksGroup.post(
        '/report',
        (ZestRequest req) async {
          final allTasks = await taskRepo.findAll();
          final rawTasks = allTasks.map((TaskEntity e) => e.toJson()).toList();
          final summary = await req
              .runHeavy<List<Map<String, dynamic>>, Map<String, dynamic>>(
            computeTaskReport,
            rawTasks,
          );
          return ZestResponse.json(summary);
        },
        summary: 'Compute CPU-heavy analytics report on IsolatePool',
      );

      tasksGroup.get(
        '/:id',
        (ZestRequest req) async {
          final id = int.tryParse(req.param('id'));
          if (id == null) {
            throw BadRequestException(message: 'Task ID must be an integer.');
          }

          final taskJson = await req.getOrSetCache<Map<String, dynamic>>(
            'tasks:item:$id',
            () async {
              final found = await taskRepo.findById(id);
              if (found == null) {
                throw NotFoundException(message: 'Task $id not found.');
              }
              return found.toJson();
            },
            ttl: const Duration(seconds: 60),
          );
          return ZestResponse.json(taskJson);
        },
        summary: 'Fetch task by ID (cached)',
      );

      tasksGroup.patch(
        '/:id',
        (ZestRequest req) async {
          final id = int.tryParse(req.param('id'));
          if (id == null) {
            throw BadRequestException(message: 'Task ID must be an integer.');
          }
          final patch = await req.validateBody(updateTaskSchema);
          final existing = await taskRepo.findById(id);
          if (existing == null) {
            throw NotFoundException(message: 'Task $id not found.');
          }

          final updated = await taskRepo.update(
            id,
            TaskEntity(
              id: existing.id,
              title: (patch['title'] as String?) ?? existing.title,
              description: patch.containsKey('description')
                  ? patch['description'] as String?
                  : existing.description,
              status: (patch['status'] as String?) ?? existing.status,
              priority:
                  (patch['priority'] as num?)?.toInt() ?? existing.priority,
              ownerId: existing.ownerId,
              createdAt: existing.createdAt,
            ),
          );

          await req.cache?.clear();
          final eventPayload = updated.toJson();
          unawaited(
            wsRooms.broadcastToRoom('tasks', <String, dynamic>{
              'event': 'task.updated',
              'data': eventPayload,
            }),
          );
          sseBroadcaster.publishJson(
            'task.updated',
            eventPayload,
            id: '${updated.id}',
          );

          return ZestResponse.json(eventPayload);
        },
        middlewares: <ZestMiddleware>[
          requirePermissions(const <String>['tasks:write']),
        ],
        summary: 'Update an existing task',
        requestSchema: updateTaskSchema,
      );

      tasksGroup.delete(
        '/:id',
        (ZestRequest req) async {
          final id = int.tryParse(req.param('id'));
          if (id == null) {
            throw BadRequestException(message: 'Task ID must be an integer.');
          }
          final deletedCount = await taskRepo.deleteById(id);
          if (deletedCount == 0) {
            throw NotFoundException(message: 'Task $id not found.');
          }
          await req.cache?.clear();
          return ZestResponse.empty();
        },
        middlewares: <ZestMiddleware>[
          requireRoles(const <String>['admin']),
        ],
        roles: const <String>['admin'],
        summary: 'Delete a task (admin only)',
      );
    },
  );

  // Real-time WebSocket room endpoint & SSE event stream.
  app.ws(
    '/ws/tasks',
    (ZestWebSocket socket, ZestRequest req) {
      final room = req.query('room') ?? 'tasks';
      socket.joinRoom(room);
      unawaited(
        socket.sendJson(<String, dynamic>{
          'event': 'connected',
          'room': room,
          'socketId': socket.id,
        }),
      );
    },
    roomManager: wsRooms,
  );

  app.get(
    '/sse/tasks',
    (ZestRequest req) => sseBroadcaster.connect(req),
    excludeFromOpenApi: true,
  );

  return app;
}

Future<void> main() async {
  final app = await createTaskTrackerApp();
  await app.listen();
  await app.done;
}
