import 'dart:async';

/// Synchronous resource cleanup contract for services and scoped dependencies
/// managed by `ZestContainer` or `ZestScope`.
abstract interface class Disposable {
  /// Synchronously releases resources held by this instance.
  void dispose();
}

/// Asynchronous resource cleanup contract for services and scoped dependencies
/// managed by `ZestContainer` or `ZestScope`.
abstract interface class AsyncDisposable {
  /// Releases resources held by this instance, optionally asynchronously.
  FutureOr<void> dispose();
}
