import 'dart:async';

import 'package:meta/meta.dart';

/// Current lifecycle phase of a `Zest` application.
enum ZestLifecycleState {
  /// Application has been constructed and [ZestLifecycle.onInit] has not run.
  created,

  /// Lifecycle hooks are initializing sequentially.
  booting,

  /// All initialization hooks completed and the application is active.
  running,

  /// Graceful shutdown is in progress.
  shuttingDown,

  /// Graceful shutdown completed.
  stopped,

  /// Initialization failed and initialized hooks were rolled back.
  failed,
}

/// Lifecycle contract for Zest services, pools, and plugins requiring ordered
/// startup initialization and reverse-order graceful shutdown.
abstract interface class ZestLifecycle {
  /// Invoked sequentially during application startup (`boot` / `start`).
  FutureOr<void> onInit();

  /// Invoked during graceful shutdown in reverse registration order.
  FutureOr<void> onShutdown();
}

/// Callback-based implementation of [ZestLifecycle].
final class CallbackZestLifecycle implements ZestLifecycle {
  /// Creates a [CallbackZestLifecycle] from optional [onInit] and [onShutdown]
  /// callbacks.
  const CallbackZestLifecycle({
    FutureOr<void> Function()? onInit,
    FutureOr<void> Function()? onShutdown,
    this.name,
  })  : _onInit = onInit,
        _onShutdown = onShutdown;

  final FutureOr<void> Function()? _onInit;
  final FutureOr<void> Function()? _onShutdown;

  /// Optional diagnostic label for this lifecycle hook.
  final String? name;

  @override
  FutureOr<void> onInit() {
    final callback = _onInit;
    if (callback != null) {
      return callback();
    }
  }

  @override
  FutureOr<void> onShutdown() {
    final callback = _onShutdown;
    if (callback != null) {
      return callback();
    }
  }

  @override
  String toString() => name ?? 'CallbackZestLifecycle';
}

/// Error or timeout recorded while shutting down a [ZestLifecycle] hook.
@immutable
class ZestLifecycleError {
  /// Creates a [ZestLifecycleError].
  const ZestLifecycleError({
    required this.hook,
    required this.error,
    required this.stackTrace,
  });

  /// Hook that failed or timed out during shutdown.
  final ZestLifecycle hook;

  /// Thrown error or [TimeoutException].
  final Object error;

  /// Stack trace captured for [error].
  final StackTrace stackTrace;

  @override
  String toString() => 'ZestLifecycleError($hook): $error';
}

/// Callback invoked whenever a [ZestLifecycle] hook throws or times out during
/// graceful shutdown.
typedef ZestErrorHandler = void Function(
  ZestLifecycle hook,
  Object error,
  StackTrace stackTrace,
);
