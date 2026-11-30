import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../auth/password_hasher.dart' as pwd;
import '../core/exceptions.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';

/// Cryptographic and path-safety utility helpers for Zest applications.
abstract final class SecurityUtils {
  static final Random _secureRandom = Random.secure();

  /// Compares two byte lists in constant time to prevent timing attacks.
  static bool constantTimeBytesEquals(List<int> a, List<int> b) =>
      pwd.constantTimeEquals(a, b);

  /// Compares two strings in constant time over UTF-8 code units.
  static bool constantTimeEquals(String a, String b) =>
      constantTimeBytesEquals(utf8.encode(a), utf8.encode(b));

  /// Generates a cryptographically secure random token encoded as unpadded
  /// base64url (when [urlSafe] is `true`, default) or lowercase hexadecimal.
  static String generateSecureToken({
    int byteLength = 32,
    bool urlSafe = true,
    Random? random,
  }) {
    RangeError.checkValueInInterval(byteLength, 1, 4096, 'byteLength');
    final rng = random ?? _secureRandom;
    final bytes = Uint8List(byteLength);
    for (var i = 0; i < byteLength; i++) {
      bytes[i] = rng.nextInt(256);
    }
    if (urlSafe) {
      return base64Url.encode(bytes).replaceAll('=', '');
    }
    return bytesToHex(bytes);
  }

  /// Computes lowercase hexadecimal SHA-256 digest of [bytes].
  static String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

  /// Computes lowercase hexadecimal SHA-256 digest of UTF-8 [value].
  static String sha256StringHex(String value) => sha256Hex(utf8.encode(value));

  /// Encodes [bytes] to lowercase hexadecimal.
  static String bytesToHex(List<int> bytes) {
    final buffer = StringBuffer();
    for (final byte in bytes) {
      buffer.write((byte & 0xff).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// Safely joins [relativePath] under [baseDir], throwing [BadRequestException]
  /// if [relativePath] attempts traversal outside [baseDir], is absolute, or
  /// contains null bytes.
  static String safePathJoin(String baseDir, String relativePath) {
    if (baseDir.trim().isEmpty) {
      throw ArgumentError.value(
          baseDir, 'baseDir', 'Base dir cannot be empty.');
    }
    if (relativePath.contains('\x00') || baseDir.contains('\x00')) {
      throw BadRequestException(
        message: 'Path contains invalid null byte.',
        code: 'INVALID_PATH',
      );
    }

    final trimmedRelative = relativePath.trim();
    if (trimmedRelative.isEmpty) {
      throw BadRequestException(
        message: 'Relative path cannot be empty.',
        code: 'INVALID_PATH',
      );
    }

    // Normalize backslashes consistently on POSIX and Windows so `..\` fails everywhere.
    final normalizedInput = trimmedRelative.replaceAll(r'\', '/');
    if (normalizedInput.startsWith('/') ||
        p.isAbsolute(trimmedRelative) ||
        RegExp(r'^[A-Za-z]:').hasMatch(normalizedInput)) {
      throw BadRequestException(
        message: 'Absolute paths are not permitted inside safePathJoin.',
        code: 'PATH_TRAVERSAL',
      );
    }

    final baseNormalized = p.normalize(p.absolute(baseDir));
    final joined = p.normalize(p.join(baseNormalized, trimmedRelative));

    final within =
        p.equals(joined, baseNormalized) || p.isWithin(baseNormalized, joined);
    if (!within) {
      throw BadRequestException(
        message: 'Path escapes base directory boundaries.',
        code: 'PATH_TRAVERSAL',
      );
    }
    return joined;
  }
}

/// Top-level convenience alias for [SecurityUtils.safePathJoin].
String safePathJoin(String baseDir, String relativePath) =>
    SecurityUtils.safePathJoin(baseDir, relativePath);

/// Constant-time HMAC-SHA signature generator and verifier with optional replay
/// window validation (`maxAge`).
class HmacVerifier {
  /// Creates an [HmacVerifier] using raw secret key [secretBytes].
  HmacVerifier({
    required List<int> secretBytes,
    this.hashAlgorithm = sha256,
    this.maxAge,
    DateTime Function()? clock,
  })  : _secretBytes = List<int>.unmodifiable(secretBytes),
        _clock = clock ?? DateTime.now {
    if (_secretBytes.isEmpty) {
      throw ArgumentError.value(
        secretBytes,
        'secretBytes',
        'HMAC secret cannot be empty.',
      );
    }
  }

  /// Creates an [HmacVerifier] using UTF-8 bytes of [secret].
  factory HmacVerifier.fromSecret(
    String secret, {
    Hash hashAlgorithm = sha256,
    Duration? maxAge,
    DateTime Function()? clock,
  }) {
    return HmacVerifier(
      secretBytes: utf8.encode(secret),
      hashAlgorithm: hashAlgorithm,
      maxAge: maxAge,
      clock: clock,
    );
  }

  final List<int> _secretBytes;
  final DateTime Function() _clock;

  /// Digest algorithm used for HMAC calculation (defaults to SHA-256).
  final Hash hashAlgorithm;

  /// Optional maximum tolerated age for signed timestamps during verification.
  final Duration? maxAge;

  /// Computes raw HMAC digest bytes for [payload] (`List<int>` or `String`).
  Uint8List computeBytes(Object payload) {
    final bytes = _toPayloadBytes(payload);
    final digest = Hmac(hashAlgorithm, _secretBytes).convert(bytes);
    return Uint8List.fromList(digest.bytes);
  }

  /// Computes lowercase hexadecimal HMAC signature for [payload].
  String computeHex(Object payload) =>
      SecurityUtils.bytesToHex(computeBytes(payload));

  /// Computes Base64 HMAC signature for [payload].
  String computeBase64(Object payload) => base64.encode(computeBytes(payload));

  /// Verifies [signatureHex] against [payload] in constant time, enforcing
  /// [maxAge] replay protection when configured.
  bool verifyHex(
    Object payload,
    String signatureHex, {
    DateTime? timestamp,
    int? timestampSeconds,
    Duration? maxAge,
  }) {
    if (!_checkTimestamp(
      timestamp: timestamp,
      timestampSeconds: timestampSeconds,
      effectiveMaxAge: maxAge ?? this.maxAge,
    )) {
      return false;
    }

    final normalizedCandidate = signatureHex.trim().toLowerCase();
    if (normalizedCandidate.isEmpty) {
      return false;
    }
    final expectedHex = computeHex(payload);
    return SecurityUtils.constantTimeEquals(expectedHex, normalizedCandidate);
  }

  /// Verifies [signatureBase64] against [payload] in constant time, enforcing
  /// [maxAge] replay protection when configured.
  bool verifyBase64(
    Object payload,
    String signatureBase64, {
    DateTime? timestamp,
    int? timestampSeconds,
    Duration? maxAge,
  }) {
    if (!_checkTimestamp(
      timestamp: timestamp,
      timestampSeconds: timestampSeconds,
      effectiveMaxAge: maxAge ?? this.maxAge,
    )) {
      return false;
    }

    final trimmed = signatureBase64.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    try {
      final candidateBytes = base64.decode(trimmed);
      final expectedBytes = computeBytes(payload);
      return SecurityUtils.constantTimeBytesEquals(
        expectedBytes,
        candidateBytes,
      );
    } on FormatException {
      return false;
    }
  }

  bool _checkTimestamp({
    DateTime? timestamp,
    int? timestampSeconds,
    Duration? effectiveMaxAge,
  }) {
    if (effectiveMaxAge == null) {
      return true;
    }
    final DateTime? signedAt;
    if (timestamp != null) {
      signedAt = timestamp.toUtc();
    } else if (timestampSeconds != null) {
      signedAt = DateTime.fromMillisecondsSinceEpoch(
        timestampSeconds * 1000,
        isUtc: true,
      );
    } else {
      return false;
    }

    final now = _clock().toUtc();
    return now.difference(signedAt).abs() <= effectiveMaxAge;
  }

  static List<int> _toPayloadBytes(Object payload) {
    if (payload is List<int>) {
      return payload;
    }
    if (payload is String) {
      return utf8.encode(payload);
    }
    throw ArgumentError.value(
      payload,
      'payload',
      'HMAC payload must be a String or List<int>.',
    );
  }
}

/// Supported HMAC algorithms for RFC 6238 TOTP generation and verification.
enum TotpAlgorithm {
  sha1,
  sha256,
}

/// Numeric OTP and RFC 6238 TOTP generator and constant-time window verifier.
abstract final class OtpTotpHelper {
  static const String _base32Alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  static final Random _secureRandom = Random.secure();

  /// Generates a cryptographically random zero-padded numeric OTP of [length].
  static String generateNumericOtp({
    int length = 6,
    Random? random,
  }) {
    RangeError.checkValueInInterval(length, 4, 12, 'length');
    final rng = random ?? _secureRandom;
    final buffer = StringBuffer();
    for (var i = 0; i < length; i++) {
      buffer.write(rng.nextInt(10));
    }
    return buffer.toString();
  }

  /// Generates a random Base32-encoded shared secret compatible with standard
  /// authenticator apps.
  static String generateTotpSecret({
    int byteLength = 20,
    Random? random,
  }) {
    RangeError.checkValueInInterval(byteLength, 10, 128, 'byteLength');
    final rng = random ?? _secureRandom;
    final bytes = Uint8List(byteLength);
    for (var i = 0; i < byteLength; i++) {
      bytes[i] = rng.nextInt(256);
    }
    return encodeBase32(bytes);
  }

  /// Generates an RFC 6238 TOTP code for [secret] (Base32 by default unless
  /// [isBase32Secret] is `false`).
  static String generateTotp(
    String secret, {
    DateTime? timestamp,
    int digits = 6,
    int periodSeconds = 30,
    TotpAlgorithm algorithm = TotpAlgorithm.sha1,
    bool isBase32Secret = true,
  }) {
    final keyBytes =
        isBase32Secret ? decodeBase32(secret) : utf8.encode(secret);
    return generateTotpFromBytes(
      keyBytes,
      timestamp: timestamp,
      digits: digits,
      periodSeconds: periodSeconds,
      algorithm: algorithm,
    );
  }

  /// Generates an RFC 6238 TOTP code from raw shared [secretBytes].
  static String generateTotpFromBytes(
    List<int> secretBytes, {
    DateTime? timestamp,
    int digits = 6,
    int periodSeconds = 30,
    TotpAlgorithm algorithm = TotpAlgorithm.sha1,
  }) {
    if (secretBytes.isEmpty) {
      throw ArgumentError.value(
        secretBytes,
        'secretBytes',
        'TOTP secret cannot be empty.',
      );
    }
    RangeError.checkValueInInterval(digits, 4, 10, 'digits');
    if (periodSeconds < 1) {
      throw RangeError.value(
        periodSeconds,
        'periodSeconds',
        'periodSeconds must be >= 1.',
      );
    }

    final seconds =
        (timestamp ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
    final counter = seconds ~/ periodSeconds;
    return _hotpForCounter(secretBytes, counter, digits, algorithm);
  }

  /// Verifies a user-supplied TOTP [code] against [secret] across
  /// `[-window, +window]` time steps in constant time.
  static bool verifyTotp(
    String secret,
    String code, {
    DateTime? timestamp,
    int digits = 6,
    int periodSeconds = 30,
    int window = 1,
    TotpAlgorithm algorithm = TotpAlgorithm.sha1,
    bool isBase32Secret = true,
  }) {
    final normalizedCode = code.trim();
    if (normalizedCode.length != digits ||
        !RegExp(r'^\d+$').hasMatch(normalizedCode)) {
      return false;
    }
    RangeError.checkNotNegative(window, 'window');

    final List<int> keyBytes;
    try {
      keyBytes = isBase32Secret ? decodeBase32(secret) : utf8.encode(secret);
    } on FormatException {
      return false;
    }
    if (keyBytes.isEmpty) {
      return false;
    }

    final seconds =
        (timestamp ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
    final baseCounter = seconds ~/ periodSeconds;

    var matched = false;
    for (var offset = -window; offset <= window; offset++) {
      final counter = baseCounter + offset;
      if (counter < 0) {
        continue;
      }
      final candidate = _hotpForCounter(keyBytes, counter, digits, algorithm);
      if (SecurityUtils.constantTimeEquals(candidate, normalizedCode)) {
        matched = true;
      }
    }
    return matched;
  }

  /// Encodes raw bytes using RFC 4648 Base32 without padding.
  static String encodeBase32(List<int> bytes) {
    if (bytes.isEmpty) {
      return '';
    }
    final out = StringBuffer();
    var buffer = 0;
    var bitsLeft = 0;
    for (final byte in bytes) {
      buffer = (buffer << 8) | (byte & 0xff);
      bitsLeft += 8;
      while (bitsLeft >= 5) {
        final idx = (buffer >> (bitsLeft - 5)) & 0x1f;
        bitsLeft -= 5;
        out.write(_base32Alphabet[idx]);
      }
    }
    if (bitsLeft > 0) {
      final idx = (buffer << (5 - bitsLeft)) & 0x1f;
      out.write(_base32Alphabet[idx]);
    }
    return out.toString();
  }

  /// Decodes an RFC 4648 Base32 string (case-insensitive, spaces/padding
  /// ignored).
  static Uint8List decodeBase32(String input) {
    final clean = input.replaceAll(RegExp(r'[\s=]+'), '').toUpperCase();
    if (clean.isEmpty) {
      return Uint8List(0);
    }

    final bytes = <int>[];
    var buffer = 0;
    var bitsLeft = 0;
    for (var i = 0; i < clean.length; i++) {
      final val = _base32Alphabet.indexOf(clean[i]);
      if (val < 0) {
        throw FormatException('Invalid Base32 character "${clean[i]}".');
      }
      buffer = (buffer << 5) | val;
      bitsLeft += 5;
      if (bitsLeft >= 8) {
        bitsLeft -= 8;
        bytes.add((buffer >> bitsLeft) & 0xff);
      }
    }
    return Uint8List.fromList(bytes);
  }

  static String _hotpForCounter(
    List<int> secretBytes,
    int counter,
    int digits,
    TotpAlgorithm algorithm,
  ) {
    final counterBytes = Uint8List(8);
    var value = counter;
    for (var i = 7; i >= 0; i--) {
      counterBytes[i] = value & 0xff;
      value >>= 8;
    }

    final hash = switch (algorithm) {
      TotpAlgorithm.sha1 => sha1,
      TotpAlgorithm.sha256 => sha256,
    };
    final digest = Hmac(hash, secretBytes).convert(counterBytes).bytes;
    final offset = digest.last & 0x0f;
    final binary = ((digest[offset] & 0x7f) << 24) |
        ((digest[offset + 1] & 0xff) << 16) |
        ((digest[offset + 2] & 0xff) << 8) |
        (digest[offset + 3] & 0xff);

    final modulo = _pow10(digits);
    return (binary % modulo).toString().padLeft(digits, '0');
  }

  static int _pow10(int exp) {
    var result = 1;
    for (var i = 0; i < exp; i++) {
      result *= 10;
    }
    return result;
  }
}

/// Attaches hardened default HTTP security headers (`X-Content-Type-Options`,
/// `X-Frame-Options`, `Referrer-Policy`, `X-XSS-Protection`, plus optional CSP
/// and HSTS) to outgoing responses.
ZestMiddleware securityHeadersMiddleware({
  String contentTypeOptions = 'nosniff',
  String frameOptions = 'DENY',
  String referrerPolicy = 'no-referrer',
  String xssProtection = '0',
  String? contentSecurityPolicy,
  String? strictTransportSecurity,
  Map<String, String> customHeaders = const <String, String>{},
  bool overwriteExisting = false,
}) {
  final headersToApply = <String, String>{
    'x-content-type-options': contentTypeOptions,
    'x-frame-options': frameOptions,
    'referrer-policy': referrerPolicy,
    'x-xss-protection': xssProtection,
    if (contentSecurityPolicy != null)
      'content-security-policy': contentSecurityPolicy,
    if (strictTransportSecurity != null)
      'strict-transport-security': strictTransportSecurity,
    for (final entry in customHeaders.entries)
      entry.key.toLowerCase(): entry.value,
  };

  return (ZestRequest request, ZestNext next) async {
    final response = await Future<ZestResponse>.sync(() => next(request));
    for (final entry in headersToApply.entries) {
      if (overwriteExisting || response.header(entry.key) == null) {
        response.setHeader(entry.key, entry.value);
      }
    }
    return response;
  };
}
