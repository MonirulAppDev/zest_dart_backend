import 'dart:async';

import '../http/request.dart';
import '../http/response.dart';

/// Continuation callback invoking the next middleware or terminal route handler.
typedef ZestNext = FutureOr<ZestResponse> Function(ZestRequest request);

/// Composable HTTP middleware signature.
///
/// Middlewares can inspect/modify [request], attach context via
/// `request.setValue`, short-circuit with an early [ZestResponse], or invoke
/// `next(request)` and inspect/transform the returned [ZestResponse] on unwind.
typedef ZestMiddleware = FutureOr<ZestResponse> Function(
  ZestRequest request,
  ZestNext next,
);

/// Composes [middlewares] around [handler] so middlewares execute in order
/// (`middlewares[0] -> ... -> middlewares[n-1] -> handler`) and unwind in
/// reverse order.
ZestNext composeMiddlewarePipeline(
  List<ZestMiddleware> middlewares,
  ZestNext handler,
) {
  if (middlewares.isEmpty) {
    return handler;
  }
  var next = handler;
  for (var i = middlewares.length - 1; i >= 0; i--) {
    final middleware = middlewares[i];
    final currentNext = next;
    next = (ZestRequest request) => middleware(request, currentNext);
  }
  return next;
}
