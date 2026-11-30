import 'package:meta/meta.dart';

import '../queue/job_queue.dart';
import '../security/security_toolkit.dart';
import '../validation/dto.dart';

/// Multi-channel notification payload routed by [NotificationDispatcher].
@immutable
class NotificationPayload implements ZestSerializable {
  /// Creates a [NotificationPayload].
  NotificationPayload({
    required this.recipient,
    required this.title,
    required this.body,
    List<String> channels = const <String>[],
    Map<String, dynamic> data = const <String, dynamic>{},
    Map<String, dynamic> metadata = const <String, dynamic>{},
  })  : channels = List<String>.unmodifiable(
          channels
              .map((String c) => c.trim().toLowerCase())
              .where((String c) => c.isNotEmpty),
        ),
        data = Map<String, dynamic>.unmodifiable(data),
        metadata = Map<String, dynamic>.unmodifiable(metadata);

  /// Target recipient identifier (user ID, email, device token, or phone).
  final String recipient;

  /// Short notification title / subject.
  final String title;

  /// Main notification message text.
  final String body;

  /// Ordered target channel names (`'email'`, `'push'`, `'sms'`, `'webhook'`).
  final List<String> channels;

  /// Structured application data payload delivered alongside message text.
  final Map<String, dynamic> data;

  /// Provider-specific delivery metadata (badges, sound, tags, priority).
  final Map<String, dynamic> metadata;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'recipient': recipient,
        'title': title,
        'body': body,
        'channels': channels,
        if (data.isNotEmpty) 'data': data,
        if (metadata.isNotEmpty) 'metadata': metadata,
      };
}

/// Per-channel delivery status returned by [NotificationChannel.send].
@immutable
class NotificationResult implements ZestSerializable {
  /// Creates a [NotificationResult].
  const NotificationResult({
    required this.channel,
    required this.success,
    this.messageId,
    this.error,
  });

  /// Channel name that attempted delivery.
  final String channel;

  /// Whether delivery succeeded on [channel].
  final bool success;

  /// Optional provider message receipt identifier.
  final String? messageId;

  /// Diagnostic error description when [success] is `false`.
  final String? error;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'channel': channel,
        'success': success,
        if (messageId != null) 'messageId': messageId,
        if (error != null) 'error': error,
      };
}

/// Pluggable delivery backend for a single channel (`email`, `sms`, `push`,
/// `webhook`).
abstract interface class NotificationChannel {
  /// Canonical channel name matched against [NotificationPayload.channels].
  String get name;

  /// Attempts to deliver [payload] over this channel.
  Future<NotificationResult> send(NotificationPayload payload);
}

/// In-memory [NotificationChannel] capturing notifications for tests and local
/// development.
class InMemoryNotificationChannel implements NotificationChannel {
  /// Creates an [InMemoryNotificationChannel].
  InMemoryNotificationChannel(
    this.name, {
    this.shouldFail = false,
    this.throwError,
    this.errorMessage = 'Simulated notification channel failure.',
  });

  @override
  final String name;

  /// When `true`, returns `NotificationResult(success: false)` instead of
  /// recording success.
  bool shouldFail;

  /// Optional exception instance thrown during [send] to test exception
  /// isolation.
  Object? throwError;

  /// Failure reason returned when [shouldFail] is `true`.
  final String errorMessage;

  final List<NotificationPayload> _sent = <NotificationPayload>[];

  /// Unmodifiable snapshot of notifications successfully received by this
  /// channel.
  List<NotificationPayload> get sentNotifications =>
      List<NotificationPayload>.unmodifiable(_sent);

  /// Clears captured payloads.
  void clear() => _sent.clear();

  @override
  Future<NotificationResult> send(NotificationPayload payload) async {
    if (throwError != null) {
      Error.throwWithStackTrace(throwError!, StackTrace.current);
    }
    if (shouldFail) {
      return NotificationResult(
        channel: name,
        success: false,
        error: errorMessage,
      );
    }
    _sent.add(payload);
    return NotificationResult(
      channel: name,
      success: true,
      messageId: SecurityUtils.generateSecureToken(
        byteLength: 8,
        urlSafe: false,
      ),
    );
  }
}

/// Aggregated multi-channel delivery summary returned by
/// [NotificationDispatcher.dispatch].
@immutable
class NotificationDispatchReport {
  /// Creates a [NotificationDispatchReport].
  NotificationDispatchReport(List<NotificationResult> results)
      : results = List<NotificationResult>.unmodifiable(results);

  /// Per-channel [NotificationResult] entries.
  final List<NotificationResult> results;

  /// Returns `true` when every attempted channel succeeded.
  bool get allSucceeded =>
      results.isNotEmpty && results.every((NotificationResult r) => r.success);

  /// Returns `true` when at least one channel succeeded.
  bool get anySucceeded => results.any((NotificationResult r) => r.success);

  /// Returns `true` when one or more channels failed.
  bool get hasFailures => results.any((NotificationResult r) => !r.success);

  /// Unmodifiable list of failed channel results.
  List<NotificationResult> get failures =>
      List<NotificationResult>.unmodifiable(
        results.where((NotificationResult r) => !r.success),
      );

  /// Looks up the result for [channelName] (case-insensitive), or `null`.
  NotificationResult? forChannel(String channelName) {
    final lower = channelName.trim().toLowerCase();
    for (final result in results) {
      if (result.channel.toLowerCase() == lower) {
        return result;
      }
    }
    return null;
  }
}

/// Multi-channel notification fan-out router supporting parallel or sequential
/// dispatch, fault isolation across channels, and optional [JobQueue] offloading.
class NotificationDispatcher {
  /// Creates a [NotificationDispatcher] pre-populated with [channels].
  NotificationDispatcher({
    Iterable<NotificationChannel> channels = const <NotificationChannel>[],
    this.jobQueue,
    this.queueJobType = 'zest.notification.dispatch',
    this.parallelByDefault = true,
  }) {
    for (final channel in channels) {
      registerChannel(channel);
    }
    if (jobQueue != null) {
      registerQueueHandler(jobQueue!);
    }
  }

  /// Optional default [JobQueue] backing [dispatchAsync].
  final JobQueue? jobQueue;

  /// Job type key registered on [JobQueue] for queued notifications.
  final String queueJobType;

  /// Whether [dispatch] fans out channels concurrently by default.
  final bool parallelByDefault;

  final Map<String, NotificationChannel> _channels =
      <String, NotificationChannel>{};

  /// Registers or replaces a [channel] keyed by lowercase `channel.name`.
  void registerChannel(NotificationChannel channel) {
    final key = channel.name.trim().toLowerCase();
    if (key.isEmpty) {
      throw ArgumentError.value(
        channel.name,
        'channel.name',
        'NotificationChannel name cannot be empty.',
      );
    }
    _channels[key] = channel;
  }

  /// Returns the registered [NotificationChannel] for [name], or `null`.
  NotificationChannel? channel(String name) =>
      _channels[name.trim().toLowerCase()];

  /// Unmodifiable view of registered channel names.
  Set<String> get registeredChannels =>
      Set<String>.unmodifiable(_channels.keys);

  /// Registers this dispatcher's handler onto [queue].
  void registerQueueHandler(JobQueue queue) {
    queue.registerHandler<NotificationPayload>(
      queueJobType,
      (NotificationPayload payload, JobContext _) => dispatch(payload),
    );
  }

  /// Dispatches [payload] across `payload.channels` (or all registered channels
  /// if `payload.channels` is empty), isolating per-channel failures into
  /// [NotificationDispatchReport].
  Future<NotificationDispatchReport> dispatch(
    NotificationPayload payload, {
    bool? parallel,
  }) async {
    final targetNames = payload.channels.isEmpty
        ? _channels.keys.toList(growable: false)
        : payload.channels;
    if (targetNames.isEmpty) {
      throw ArgumentError(
        'No target notification channels specified or registered.',
      );
    }

    final runInParallel = parallel ?? parallelByDefault;
    if (runInParallel) {
      final results = await Future.wait<NotificationResult>(
        targetNames.map((String name) => _sendToSingleChannel(name, payload)),
      );
      return NotificationDispatchReport(results);
    }

    final results = <NotificationResult>[];
    for (final name in targetNames) {
      results.add(await _sendToSingleChannel(name, payload));
    }
    return NotificationDispatchReport(results);
  }

  /// Enqueues [payload] onto [queue] (or [jobQueue]) for background delivery.
  Future<JobEnvelope> dispatchAsync(
    NotificationPayload payload, {
    JobQueue? queue,
    int priority = 0,
    Duration delay = Duration.zero,
    int maxAttempts = 3,
  }) {
    final targetQueue = queue ?? jobQueue;
    if (targetQueue == null) {
      throw StateError(
        'NotificationDispatcher.dispatchAsync() requires a JobQueue passed '
        'via queue: or NotificationDispatcher(jobQueue: ...).',
      );
    }
    if (!identical(targetQueue, jobQueue)) {
      registerQueueHandler(targetQueue);
    }
    return targetQueue.enqueue<NotificationPayload>(
      queueJobType,
      payload,
      priority: priority,
      delay: delay,
      maxAttempts: maxAttempts,
    );
  }

  Future<NotificationResult> _sendToSingleChannel(
    String channelName,
    NotificationPayload payload,
  ) async {
    final target = _channels[channelName];
    if (target == null) {
      return NotificationResult(
        channel: channelName,
        success: false,
        error: 'Notification channel "$channelName" is not registered.',
      );
    }

    try {
      return await target.send(payload);
    } catch (error) {
      return NotificationResult(
        channel: channelName,
        success: false,
        error: '$error',
      );
    }
  }
}
