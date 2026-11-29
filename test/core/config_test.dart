import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('ZestConfig defaults', () {
    test('provides sensible defaults when no configuration is supplied', () {
      final config = ZestConfig.empty();

      expect(config.host, equals('0.0.0.0'));
      expect(config.port, equals(8080));
      expect(config.env, equals(ZestEnv.dev));
      expect(config.env.isDev, isTrue);
      expect(config.env.isStaging, isFalse);
      expect(config.env.isProd, isFalse);
      expect(config.isolates, equals(1));
      expect(config.shutdownTimeout, equals(const Duration(seconds: 10)));
    });
  });

  group('ZestConfig .env parser', () {
    test('parses comments, quotes, escapes, exports, and inline comments', () {
      const envContent = '\uFEFF'
          '# Zest server configuration\n'
          '\r\n'
          'export HOST=127.0.0.1\r\n'
          'PORT=9090 # HTTP port\r\n'
          'exported_flag=true\n'
          'COLOR=#ff00aa\n'
          'PASS=abc#123\n'
          'EMPTY=\n'
          'EMPTY_COMMENT= # blank value\n'
          'DATABASE_URL=postgres://user:p=ass@localhost:5432/zest?sslmode=disable\n'
          'DOUBLE_QUOTED="hello\\nworld # not comment" # trailing comment\n'
          'MULTILINE="line1\n'
          'line2"\n'
          "SINGLE_QUOTED='raw\\nvalue # literal' # trailing\n";

      final parsed = ZestConfig.parseDotEnv(envContent);

      expect(parsed['HOST'], equals('127.0.0.1'));
      expect(parsed['PORT'], equals('9090'));
      expect(parsed['exported_flag'], equals('true'));
      expect(parsed['COLOR'], equals('#ff00aa'));
      expect(parsed['PASS'], equals('abc#123'));
      expect(parsed['EMPTY'], equals(''));
      expect(parsed['EMPTY_COMMENT'], equals(''));
      expect(
        parsed['DATABASE_URL'],
        equals('postgres://user:p=ass@localhost:5432/zest?sslmode=disable'),
      );
      expect(parsed['DOUBLE_QUOTED'], equals('hello\nworld # not comment'));
      expect(parsed['MULTILINE'], equals('line1\nline2'));
      expect(parsed['SINGLE_QUOTED'], equals(r'raw\nvalue # literal'));
    });

    test('throws ZestConfigException on malformed .env syntax', () {
      expect(
        () => ZestConfig.parseDotEnv('MISSING_EQUALS'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => ZestConfig.parseDotEnv('=no_key'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => ZestConfig.parseDotEnv('INVALID KEY=123'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => ZestConfig.parseDotEnv('UNCLOSED="abc'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => ZestConfig.parseDotEnv('TRAILING="abc" extra'),
        throwsA(isA<ZestConfigException>()),
      );
    });
  });

  group('ZestConfig precedence and loading', () {
    test('enforces overrides > environment > .env precedence', () {
      const dotEnvContent = '''
HOST=127.0.0.1
PORT=3000
APP_ENV=dev
ISOLATES=2
ONLY_DOTENV=from_dotenv
SHARED=from_dotenv
''';

      final config = ZestConfig.fromEnvContent(
        dotEnvContent,
        environment: <String, String>{
          'PORT': '4000',
          'ZEST_ENV': 'staging',
          'ZEST_ISOLATES': '4',
          'SHARED': 'from_env',
        },
        overrides: <String, String>{
          'SHARED': 'from_override',
        },
      );

      expect(config.host, equals('127.0.0.1'));
      expect(config.port, equals(4000));
      expect(config.env, equals(ZestEnv.staging));
      expect(config.env.isStaging, isTrue);
      expect(config.isolates, equals(4));
      expect(config.getString('ONLY_DOTENV'), equals('from_dotenv'));
      expect(config.getString('SHARED'), equals('from_override'));
      expect(config.containsKey('SHARED'), isTrue);
      expect(config.containsKey('MISSING'), isFalse);
      expect(
        config.toMap(),
        equals(<String, String>{
          'HOST': '127.0.0.1',
          'PORT': '4000',
          'APP_ENV': 'dev',
          'ZEST_ENV': 'staging',
          'ISOLATES': '2',
          'ZEST_ISOLATES': '4',
          'ONLY_DOTENV': 'from_dotenv',
          'SHARED': 'from_override',
        }),
      );
    });

    test('loads .env file from disk and applies overrides', () {
      final tempDir = Directory.systemTemp.createTempSync('zest_config_test_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final envFile = File(p.join(tempDir.path, '.env'));
      envFile.writeAsStringSync(
        'HOST=10.0.0.5\nPORT=7070\nENV=prod\nISOLATES=8\n',
      );

      final config = ZestConfig.load(
        envFilePath: envFile.path,
        environment: <String, String>{'PORT': '8181'},
        overrides: <String, String>{'APP_NAME': 'zest_api'},
      );

      expect(config.host, equals('10.0.0.5'));
      expect(config.port, equals(8181));
      expect(config.env, equals(ZestEnv.prod));
      expect(config.env.isProd, isTrue);
      expect(config.isolates, equals(8));
      expect(config.getRequiredString('APP_NAME'), equals('zest_api'));
    });

    test('handles missing .env file according to requireEnvFile flag', () {
      final missingPath = p.join(
        Directory.systemTemp.path,
        'missing_zest_${DateTime.now().microsecondsSinceEpoch}.env',
      );

      final optionalConfig = ZestConfig.load(
        envFilePath: missingPath,
        environment: const <String, String>{},
      );
      expect(optionalConfig.port, equals(8080));

      expect(
        () => ZestConfig.load(
          envFilePath: missingPath,
          requireEnvFile: true,
          environment: const <String, String>{},
        ),
        throwsA(isA<ZestConfigException>()),
      );
    });

    test('copyWithOverrides creates a new immutable copy', () {
      final base = ZestConfig.empty(
        overrides: const <String, String>{'KEY': 'base'},
      );
      final updated = base.copyWithOverrides(
        const <String, String>{'KEY': 'override'},
      );

      expect(base.getString('KEY'), equals('base'));
      expect(updated.getString('KEY'), equals('override'));
    });
  });

  group('ZestConfig typed accessors and validation', () {
    test('parses string, int, double, bool, duration, and environment values',
        () {
      final config = ZestConfig.empty(
        overrides: const <String, String>{
          'NAME': 'zest_service',
          'WORKERS': '4',
          'SAMPLE_RATE': '0.75',
          'BOOL_TRUE': 'YES',
          'BOOL_ON': 'on',
          'BOOL_ONE': '1',
          'BOOL_FALSE': 'False',
          'BOOL_OFF': 'off',
          'BOOL_ZERO': '0',
          'SHUTDOWN_TIMEOUT': '250ms',
          'ZEST_ENV': 'production',
        },
      );

      expect(config.getString('NAME'), equals('zest_service'));
      expect(config.getString('MISSING', defaultValue: 'fallback'), 'fallback');
      expect(config.getRequiredString('NAME'), equals('zest_service'));
      expect(config.getInt('WORKERS'), equals(4));
      expect(config.getInt('MISSING_INT', defaultValue: 99), equals(99));
      expect(config.getRequiredInt('WORKERS'), equals(4));
      expect(config.getDouble('SAMPLE_RATE'), equals(0.75));
      expect(
        config.getDouble('MISSING_DOUBLE', defaultValue: 1.5),
        equals(1.5),
      );
      expect(config.getRequiredDouble('SAMPLE_RATE'), equals(0.75));
      expect(config.getBool('BOOL_TRUE'), isTrue);
      expect(config.getBool('BOOL_ON'), isTrue);
      expect(config.getBool('BOOL_ONE'), isTrue);
      expect(config.getBool('BOOL_FALSE'), isFalse);
      expect(config.getBool('BOOL_OFF'), isFalse);
      expect(config.getBool('BOOL_ZERO'), isFalse);
      expect(config.getBool('MISSING_BOOL', defaultValue: true), isTrue);
      expect(config.getRequiredBool('BOOL_TRUE'), isTrue);
      expect(
        config.shutdownTimeout,
        equals(const Duration(milliseconds: 250)),
      );
      expect(config.env, equals(ZestEnv.prod));
    });

    test('supports SHUTDOWN_TIMEOUT_MS and duration unit suffixes', () {
      final msConfig = ZestConfig.empty(
        overrides: const <String, String>{'SHUTDOWN_TIMEOUT_MS': '1500'},
      );
      expect(
        msConfig.shutdownTimeout,
        equals(const Duration(milliseconds: 1500)),
      );

      final durationConfig = ZestConfig.empty(
        overrides: const <String, String>{
          'PLAIN': '15',
          'MIN': '2m',
          'HOUR': '1h',
        },
      );
      expect(durationConfig.getDuration('PLAIN'), const Duration(seconds: 15));
      expect(durationConfig.getDuration('MIN'), const Duration(minutes: 2));
      expect(durationConfig.getDuration('HOUR'), const Duration(hours: 1));
    });

    test('throws ZestConfigException on invalid or missing values', () {
      final config = ZestConfig.empty(
        overrides: const <String, String>{
          'BLANK': '   ',
          'BAD_INT': 'twelve',
          'BAD_DOUBLE': 'NaN',
          'BAD_BOOL': 'maybe',
          'BAD_DURATION': 'later',
          'PORT': '70000',
          'ZEST_ENV': 'qa',
          'ISOLATES': '0',
          'SHUTDOWN_TIMEOUT': '-5s',
          'HOST': '   ',
        },
      );

      expect(
        () => config.getRequiredString('MISSING'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => config.getRequiredString('BLANK'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => config.getInt('BAD_INT'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => config.getDouble('BAD_DOUBLE'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => config.getBool('BAD_BOOL'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(
        () => config.getDuration('BAD_DURATION'),
        throwsA(isA<ZestConfigException>()),
      );
      expect(() => config.port, throwsA(isA<ZestConfigException>()));
      expect(
        () => ZestConfig.empty(
          overrides: const <String, String>{'PORT': '-1'},
        ).port,
        throwsA(isA<ZestConfigException>()),
      );
      expect(() => config.env, throwsA(isA<ZestConfigException>()));
      expect(() => config.isolates, throwsA(isA<ZestConfigException>()));
      expect(() => config.shutdownTimeout, throwsA(isA<ZestConfigException>()));
      expect(() => config.host, throwsA(isA<ZestConfigException>()));
    });
  });
}
