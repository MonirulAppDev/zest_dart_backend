import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Constant-time byte slice comparison preventing timing side-channel leaks.
bool constantTimeEquals(List<int> a, List<int> b) {
  var diff = a.length ^ b.length;
  final length = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Cryptographic PBKDF2-HMAC-SHA256 password hasher generating per-password
/// random salts and verifying hashes in constant time.
class PasswordHasher {
  /// Creates a [PasswordHasher] configured with [iterations] rounds,
  /// [saltLength] random salt bytes, and [keyLength] derived hash bytes.
  PasswordHasher({
    this.iterations = 100000,
    this.saltLength = 16,
    this.keyLength = 32,
    Random? random,
  }) : _random = random ?? Random.secure() {
    RangeError.checkValueInInterval(iterations, 1, 10000000, 'iterations');
    RangeError.checkValueInInterval(saltLength, 8, 128, 'saltLength');
    RangeError.checkValueInInterval(keyLength, 16, 128, 'keyLength');
  }

  static const String _scheme = 'pbkdf2-sha256';

  /// Number of PBKDF2 iterations applied when hashing new passwords.
  final int iterations;

  /// Random salt length in bytes.
  final int saltLength;

  /// Derived key length in bytes.
  final int keyLength;

  final Random _random;

  /// Generates a random salt and hashes [plainText] using PBKDF2-HMAC-SHA256.
  ///
  /// Output format: `$pbkdf2-sha256$i=<iterations>$<base64UrlSalt>$<base64UrlKey>`.
  String hash(String plainText) {
    final salt = Uint8List(saltLength);
    for (var i = 0; i < saltLength; i++) {
      salt[i] = _random.nextInt(256);
    }

    final derived = _derivePbkdf2Sha256(
      utf8.encode(plainText),
      salt,
      iterations,
      keyLength,
    );

    final saltB64 = _encodeBase64UrlNoPad(salt);
    final keyB64 = _encodeBase64UrlNoPad(derived);
    return '\$$_scheme\$i=$iterations\$$saltB64\$$keyB64';
  }

  /// Verifies [plainText] against [encodedHash] using constant-time comparison.
  ///
  /// Returns `false` if [encodedHash] is malformed or does not match.
  bool verify(String plainText, String encodedHash) {
    final parsed = _parseHash(encodedHash);
    if (parsed == null) {
      return false;
    }

    final derived = _derivePbkdf2Sha256(
      utf8.encode(plainText),
      parsed.salt,
      parsed.iterations,
      parsed.expectedKey.length,
    );
    return constantTimeEquals(derived, parsed.expectedKey);
  }

  /// Returns `true` if [encodedHash] is malformed or uses fewer iterations than
  /// [iterations].
  bool needsRehash(String encodedHash) {
    final parsed = _parseHash(encodedHash);
    if (parsed == null) {
      return true;
    }
    return parsed.iterations < iterations ||
        parsed.expectedKey.length != keyLength;
  }

  static ({int iterations, Uint8List salt, Uint8List expectedKey})? _parseHash(
    String encodedHash,
  ) {
    final parts = encodedHash.split(r'$');
    // Leading '$' creates empty element at index 0 -> 5 parts total.
    if (parts.length != 5 || parts[0].isNotEmpty || parts[1] != _scheme) {
      return null;
    }
    final iterPart = parts[2];
    if (!iterPart.startsWith('i=')) {
      return null;
    }
    final iter = int.tryParse(iterPart.substring(2));
    if (iter == null || iter < 1) {
      return null;
    }

    try {
      final salt = base64Url.decode(base64Url.normalize(parts[3]));
      final key = base64Url.decode(base64Url.normalize(parts[4]));
      if (salt.isEmpty || key.isEmpty) {
        return null;
      }
      return (iterations: iter, salt: salt, expectedKey: key);
    } on FormatException {
      return null;
    }
  }

  static Uint8List _derivePbkdf2Sha256(
    List<int> password,
    List<int> salt,
    int iterations,
    int dkLen,
  ) {
    final hmac = Hmac(sha256, password);
    const hashLen = 32;
    final blockCount = (dkLen + hashLen - 1) ~/ hashLen;
    final output = Uint8List(blockCount * hashLen);

    final blockInput = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt);

    for (var block = 1; block <= blockCount; block++) {
      blockInput[salt.length] = (block >> 24) & 0xFF;
      blockInput[salt.length + 1] = (block >> 16) & 0xFF;
      blockInput[salt.length + 2] = (block >> 8) & 0xFF;
      blockInput[salt.length + 3] = block & 0xFF;

      var u = hmac.convert(blockInput).bytes;
      final t = Uint8List.fromList(u);

      for (var round = 1; round < iterations; round++) {
        u = hmac.convert(u).bytes;
        for (var i = 0; i < hashLen; i++) {
          t[i] ^= u[i];
        }
      }

      output.setRange((block - 1) * hashLen, block * hashLen, t);
    }

    return Uint8List.sublistView(output, 0, dkLen);
  }

  static String _encodeBase64UrlNoPad(List<int> bytes) {
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}
