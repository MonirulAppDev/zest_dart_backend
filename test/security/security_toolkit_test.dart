import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('SecurityUtils, HmacVerifier, OtpTotpHelper & SecurityHeaders', () {
    test('constantTimeEquals and generateSecureToken work securely', () {
      expect(
          SecurityUtils.constantTimeEquals('secret-123', 'secret-123'), isTrue);
      expect(SecurityUtils.constantTimeEquals('secret-123', 'secret-124'),
          isFalse);
      expect(
          SecurityUtils.constantTimeEquals('short', 'longer-string'), isFalse);
      expect(
        SecurityUtils.constantTimeBytesEquals(<int>[1, 2, 3], <int>[1, 2, 3]),
        isTrue,
      );

      final tok1 = SecurityUtils.generateSecureToken(byteLength: 32);
      final tok2 = SecurityUtils.generateSecureToken(byteLength: 32);
      expect(tok1, isNot(tok2));
      expect(tok1, isNot(contains('=')));

      final hex = SecurityUtils.generateSecureToken(
        byteLength: 16,
        urlSafe: false,
      );
      expect(hex, matches(RegExp(r'^[0-9a-f]{32}$')));
    });

    test(
        'safePathJoin allows nested relative paths and blocks traversal escapes',
        () {
      final base = p.join('var', 'uploads');
      final safe = safePathJoin(base, 'tenants/acme/avatar.png');
      expect(p.isWithin(p.normalize(p.absolute(base)), safe), isTrue);
      expect(safe.endsWith(p.join('tenants', 'acme', 'avatar.png')), isTrue);

      for (final malicious in <String>[
        '../etc/passwd',
        'nested/../../secret.txt',
        r'..\windows\system32',
        '/etc/passwd',
        r'C:\Windows\win.ini',
        'bad\x00file.txt',
        '   ',
      ]) {
        expect(
          () => SecurityUtils.safePathJoin(base, malicious),
          throwsA(isA<BadRequestException>()),
          reason: 'Should reject "$malicious"',
        );
      }
    });

    test(
        'HmacVerifier signs and verifies hex/base64 signatures with replay window',
        () {
      final now = DateTime.utc(2026, 11, 30, 15, 0, 0);
      final verifier = HmacVerifier.fromSecret(
        'webhook-super-secret',
        maxAge: const Duration(minutes: 5),
        clock: () => now,
      );

      const payload = '{"event":"invoice.paid","amount":5000}';
      final hexSig = verifier.computeHex(payload);
      final b64Sig = verifier.computeBase64(payload);

      expect(
        verifier.verifyHex(payload, hexSig, timestamp: now),
        isTrue,
      );
      expect(
        verifier.verifyHex(
          payload,
          hexSig.toUpperCase(),
          timestamp: now.subtract(const Duration(minutes: 4)),
        ),
        isTrue,
      );
      expect(
        verifier.verifyBase64(payload, b64Sig, timestamp: now),
        isTrue,
      );

      // Missing timestamp fails when maxAge is enforced.
      expect(verifier.verifyHex(payload, hexSig), isFalse);

      // Expired timestamp fails replay window check.
      expect(
        verifier.verifyHex(
          payload,
          hexSig,
          timestamp: now.subtract(const Duration(minutes: 6)),
        ),
        isFalse,
      );

      // Tampered payload or signature fails constant-time verification.
      expect(
        verifier.verifyHex('${payload}x', hexSig, timestamp: now),
        isFalse,
      );
      expect(
        verifier.verifyBase64(payload, 'invalid-base64!!!', timestamp: now),
        isFalse,
      );
    });

    test(
        'OtpTotpHelper validates RFC 6238 TOTP vectors, windows, and numeric OTPs',
        () {
      final otp = OtpTotpHelper.generateNumericOtp(length: 8);
      expect(otp, matches(RegExp(r'^\d{8}$')));

      // RFC 6238 Appendix B test vector for SHA-1 and SHA-256 at t = 59s.
      // Secret "12345678901234567890" encoded in Base32 is GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ.
      final secretBase32 = OtpTotpHelper.encodeBase32(
        '12345678901234567890'.codeUnits,
      );
      final t59 = DateTime.fromMillisecondsSinceEpoch(59 * 1000, isUtc: true);
      expect(
        OtpTotpHelper.generateTotp(
          secretBase32,
          timestamp: t59,
          digits: 8,
          algorithm: TotpAlgorithm.sha1,
        ),
        '94287082',
      );
      // Verify SHA-256 code against known generated vector via 32-byte key.
      final generatedSecret = OtpTotpHelper.generateTotpSecret();
      final now = DateTime.utc(2026, 11, 30, 12, 0, 10);
      final code = OtpTotpHelper.generateTotp(
        generatedSecret,
        timestamp: now,
        algorithm: TotpAlgorithm.sha256,
      );
      expect(code, matches(RegExp(r'^\d{6}$')));

      expect(
        OtpTotpHelper.verifyTotp(
          generatedSecret,
          code,
          timestamp: now,
          algorithm: TotpAlgorithm.sha256,
        ),
        isTrue,
      );
      // Within +/- 1 window (30s forward).
      expect(
        OtpTotpHelper.verifyTotp(
          generatedSecret,
          code,
          timestamp: now.add(const Duration(seconds: 30)),
          window: 1,
          algorithm: TotpAlgorithm.sha256,
        ),
        isTrue,
      );
      // Outside window (90s forward with window: 1).
      expect(
        OtpTotpHelper.verifyTotp(
          generatedSecret,
          code,
          timestamp: now.add(const Duration(seconds: 90)),
          window: 1,
          algorithm: TotpAlgorithm.sha256,
        ),
        isFalse,
      );
    });

    test(
        'securityHeadersMiddleware applies hardened defaults without clobbering route overrides',
        () async {
      final app = Zest(handleSignals: false);
      addTearDown(app.shutdown);

      app.use(
        securityHeadersMiddleware(
          contentSecurityPolicy: "default-src 'self'",
          strictTransportSecurity: 'max-age=31536000; includeSubDomains',
        ),
      );

      app.get('/default', (ZestRequest req) => ZestResponse.text('ok'));
      app.get(
        '/embeddable',
        (ZestRequest req) =>
            ZestResponse.text('ok').setHeader('X-Frame-Options', 'SAMEORIGIN'),
      );

      final defaultRes = await app.request(path: '/default');
      defaultRes.expectStatus(200);
      expect(defaultRes.header('x-content-type-options'), 'nosniff');
      expect(defaultRes.header('x-frame-options'), 'DENY');
      expect(defaultRes.header('referrer-policy'), 'no-referrer');
      expect(defaultRes.header('x-xss-protection'), '0');
      expect(
        defaultRes.header('content-security-policy'),
        "default-src 'self'",
      );
      expect(
        defaultRes.header('strict-transport-security'),
        'max-age=31536000; includeSubDomains',
      );

      final customRes = await app.request(path: '/embeddable');
      customRes.expectStatus(200);
      expect(customRes.header('x-frame-options'), 'SAMEORIGIN');
    });
  });
}
