import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('PasswordHasher', () {
    test('hashes with unique random salts and verifies matching passwords', () {
      final hasher = PasswordHasher(iterations: 2000);
      final hash1 = hasher.hash('SuperSecret!123');
      final hash2 = hasher.hash('SuperSecret!123');

      expect(hash1, startsWith(r'$pbkdf2-sha256$i=2000$'));
      expect(hash1, isNot(equals(hash2)));
      expect(hasher.verify('SuperSecret!123', hash1), isTrue);
      expect(hasher.verify('SuperSecret!123', hash2), isTrue);
      expect(hasher.verify('WrongPassword', hash1), isFalse);
      expect(hasher.verify('', hash1), isFalse);
    });

    test('rejects malformed hashes and detects when rehash is needed', () {
      final lowCostHasher = PasswordHasher(iterations: 1000);
      final highCostHasher = PasswordHasher(iterations: 5000);

      final oldHash = lowCostHasher.hash('password');
      expect(highCostHasher.verify('password', oldHash), isTrue);
      expect(highCostHasher.needsRehash(oldHash), isTrue);
      expect(lowCostHasher.needsRehash(oldHash), isFalse);

      expect(highCostHasher.verify('password', 'invalid-format'), isFalse);
      expect(
        highCostHasher.verify('password', r'$argon2$i=100$abc$def'),
        isFalse,
      );
      expect(highCostHasher.needsRehash('invalid-format'), isTrue);
    });
  });
}
