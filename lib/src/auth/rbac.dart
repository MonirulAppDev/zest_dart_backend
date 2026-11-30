import 'dart:async';

import 'package:meta/meta.dart';

import '../context/zest_context.dart';
import '../core/exceptions.dart';
import '../http/request.dart';
import '../middleware/middleware.dart';
import 'jwt_service.dart';
import 'token_manager.dart';

/// Authenticated security principal attached to a [ZestRequest] by
/// [authMiddleware].
@immutable
class AuthPrincipal {
  /// Creates an [AuthPrincipal].
  AuthPrincipal({
    required this.id,
    Iterable<String> roles = const <String>[],
    Iterable<String> permissions = const <String>[],
    required this.claims,
  })  : roles = Set<String>.unmodifiable(roles),
        permissions = Set<String>.unmodifiable(permissions);

  /// Creates an [AuthPrincipal] directly from verified [JwtClaims].
  factory AuthPrincipal.fromClaims(JwtClaims claims) {
    return AuthPrincipal(
      id: claims.subject,
      roles: claims.roles,
      permissions: claims.permissions,
      claims: claims,
    );
  }

  /// Authenticated subject identifier (`claims.subject`).
  final String id;

  /// Unmodifiable set of roles granted to this principal.
  final Set<String> roles;

  /// Unmodifiable set of granular permissions granted to this principal.
  final Set<String> permissions;

  /// Full verified [JwtClaims].
  final JwtClaims claims;

  /// Returns `true` if this principal has [role].
  bool hasRole(String role) => roles.contains(role);

  /// Returns `true` if this principal holds at least one of [allowedRoles].
  bool hasAnyRole(Iterable<String> allowedRoles) =>
      allowedRoles.any(roles.contains);

  /// Returns `true` if this principal holds every role in [requiredRoles].
  bool hasAllRoles(Iterable<String> requiredRoles) =>
      requiredRoles.every(roles.contains);

  /// Returns `true` if this principal has [permission].
  bool hasPermission(String permission) => permissions.contains(permission);

  /// Returns `true` if this principal holds at least one of
  /// [allowedPermissions].
  bool hasAnyPermission(Iterable<String> allowedPermissions) =>
      allowedPermissions.any(permissions.contains);

  /// Returns `true` if this principal holds every permission in
  /// [requiredPermissions].
  bool hasAllPermissions(Iterable<String> requiredPermissions) =>
      requiredPermissions.every(permissions.contains);
}

/// Reusable authorization policy contract evaluated against an incoming
/// [ZestRequest] and authenticated [AuthPrincipal].
abstract interface class RbacPolicy {
  /// Returns `true` if access is permitted, or `false` to deny with `403`.
  FutureOr<bool> evaluate(ZestRequest request, AuthPrincipal principal);
}

/// Callback signature for inline authorization policy predicates.
typedef RbacPolicyPredicate = FutureOr<bool> Function(
  ZestRequest request,
  AuthPrincipal principal,
);

/// Callback-backed [RbacPolicy] implementation.
final class CallbackRbacPolicy implements RbacPolicy {
  /// Creates a [CallbackRbacPolicy] wrapping [predicate].
  const CallbackRbacPolicy(this.predicate);

  /// Predicate evaluated for authorization.
  final RbacPolicyPredicate predicate;

  @override
  FutureOr<bool> evaluate(ZestRequest request, AuthPrincipal principal) {
    return predicate(request, principal);
  }
}

/// Convenience auth accessors on [ZestRequest].
extension ZestRequestAuthExtension on ZestRequest {
  /// Context key used to store the authenticated [AuthPrincipal].
  static const String principalContextKey = 'zest.auth.principal';

  /// Returns the authenticated [AuthPrincipal], or `null` if unauthenticated.
  AuthPrincipal? get principal => getValue<AuthPrincipal>(principalContextKey);

  /// Returns the authenticated [AuthPrincipal], throwing
  /// [UnauthorizedException] (`401`) if the request is unauthenticated.
  AuthPrincipal requirePrincipal() {
    final p = principal;
    if (p == null) {
      throw UnauthorizedException(
        message: 'Authentication required.',
        code: 'UNAUTHENTICATED',
      );
    }
    return p;
  }
}

/// Middleware that extracts a `Bearer` token from [headerName], verifies it via
/// [jwtService], and attaches an immutable [AuthPrincipal] to the request.
///
/// When [optional] is `false` (default), missing, malformed, or invalid tokens
/// throw [UnauthorizedException] (`401`). When [optional] is `true`, missing
/// or invalid tokens proceed without attaching a principal.
ZestMiddleware authMiddleware({
  required JwtService jwtService,
  String headerName = 'authorization',
  bool optional = false,
  TokenRevocationStore? revocationStore,
  String familyClaimKey = 'familyId',
}) {
  return (ZestRequest request, ZestNext next) async {
    final rawHeader = request.header(headerName)?.trim();
    if (rawHeader == null || rawHeader.isEmpty) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'Missing authorization token.',
        code: 'MISSING_AUTH_TOKEN',
      );
    }

    final token = _extractBearerToken(rawHeader);
    if (token == null) {
      if (optional) {
        return next(request);
      }
      throw UnauthorizedException(
        message: 'Authorization header must use Bearer scheme.',
        code: 'INVALID_AUTH_SCHEME',
      );
    }

    try {
      final claims = jwtService.verifyToken(token);
      final effectiveRevocationStore =
          revocationStore ?? request.container.tryGet<TokenRevocationStore>();
      if (effectiveRevocationStore != null) {
        final family = claims.extra[familyClaimKey];
        if (family is String &&
            family.isNotEmpty &&
            await effectiveRevocationStore.isFamilyRevoked(family)) {
          throw RevokedTokenException(
            message: 'Token family has been revoked.',
            code: 'TOKEN_REUSE_DETECTED',
          );
        }
        final jti = claims.jwtId;
        if (jti != null &&
            jti.isNotEmpty &&
            await effectiveRevocationStore.isTokenRevoked(jti)) {
          throw RevokedTokenException();
        }
      }

      final principal = AuthPrincipal.fromClaims(claims);
      request.setValue<AuthPrincipal>(
        ZestRequestAuthExtension.principalContextKey,
        principal,
      );
      ZestContext.current?.userId = principal.id;
    } on UnauthorizedException {
      if (!optional) {
        rethrow;
      }
    }

    return next(request);
  };
}

/// Guard middleware requiring the authenticated principal to possess
/// [allowedRoles] (any role by default, or all roles when [requireAll] is
/// `true`).
///
/// Throws [UnauthorizedException] (`401`) when unauthenticated or
/// [ForbiddenException] (`403`) on insufficient roles.
ZestMiddleware requireRoles(
  List<String> allowedRoles, {
  bool requireAll = false,
  String message = 'Insufficient role privileges.',
}) {
  return (ZestRequest request, ZestNext next) {
    final principal = request.requirePrincipal();
    final authorized = allowedRoles.isEmpty ||
        (requireAll
            ? principal.hasAllRoles(allowedRoles)
            : principal.hasAnyRole(allowedRoles));
    if (!authorized) {
      throw ForbiddenException(
        message: message,
        code: 'INSUFFICIENT_ROLE',
      );
    }
    return next(request);
  };
}

/// Guard middleware requiring the authenticated principal to possess
/// [requiredPermissions] (all permissions by default, or any when [requireAll]
/// is `false`).
///
/// Throws [UnauthorizedException] (`401`) when unauthenticated or
/// [ForbiddenException] (`403`) on insufficient permissions.
ZestMiddleware requirePermissions(
  List<String> requiredPermissions, {
  bool requireAll = true,
  String message = 'Insufficient permissions.',
}) {
  return (ZestRequest request, ZestNext next) {
    final principal = request.requirePrincipal();
    final authorized = requiredPermissions.isEmpty ||
        (requireAll
            ? principal.hasAllPermissions(requiredPermissions)
            : principal.hasAnyPermission(requiredPermissions));
    if (!authorized) {
      throw ForbiddenException(
        message: message,
        code: 'INSUFFICIENT_PERMISSIONS',
      );
    }
    return next(request);
  };
}

/// Guard middleware enforcing a custom [predicate] policy over [ZestRequest]
/// and the authenticated [AuthPrincipal].
ZestMiddleware requirePolicy(
  RbacPolicyPredicate predicate, {
  String message = 'Access denied',
}) {
  return (ZestRequest request, ZestNext next) async {
    final principal = request.requirePrincipal();
    final allowed =
        await Future<bool>.sync(() => predicate(request, principal));
    if (!allowed) {
      throw ForbiddenException(
        message: message,
        code: 'POLICY_DENIED',
      );
    }
    return next(request);
  };
}

/// Guard middleware evaluating an [RbacPolicy] instance.
ZestMiddleware requireRbacPolicy(
  RbacPolicy policy, {
  String message = 'Access denied',
}) {
  return requirePolicy(policy.evaluate, message: message);
}

String? _extractBearerToken(String headerValue) {
  final spaceIndex = headerValue.indexOf(' ');
  if (spaceIndex <= 0) {
    return null;
  }
  final scheme = headerValue.substring(0, spaceIndex);
  if (scheme.toLowerCase() != 'bearer') {
    return null;
  }
  final token = headerValue.substring(spaceIndex + 1).trim();
  return token.isEmpty ? null : token;
}
