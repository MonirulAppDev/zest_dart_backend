import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zest/zest.dart';

class _FakeProcess implements CliManagedProcess {
  _FakeProcess(this.executable, this.arguments, {this.environment});

  final String executable;
  final List<String> arguments;
  final Map<String, String>? environment;

  final StreamController<List<int>> _stdoutController =
      StreamController<List<int>>();
  final StreamController<List<int>> _stderrController =
      StreamController<List<int>>();
  final Completer<int> _exitCompleter = Completer<int>();
  final List<ProcessSignal> killSignals = <ProcessSignal>[];

  @override
  Stream<List<int>> get stdout => _stdoutController.stream;

  @override
  Stream<List<int>> get stderr => _stderrController.stream;

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killSignals.add(signal);
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(0);
    }
    unawaited(_stdoutController.close());
    unawaited(_stderrController.close());
    return true;
  }

  void complete([int code = 0]) {
    if (!_exitCompleter.isCompleted) {
      _exitCompleter.complete(code);
    }
    unawaited(_stdoutController.close());
    unawaited(_stderrController.close());
  }
}

void main() {
  Future<(int, String, String)> invokeCli(
    List<String> args, {
    String? workingDirectory,
    CliProcessRunner? processRunner,
    CliProcessStarter? processStarter,
    CliHttpGetText? httpGetText,
    DateTime Function()? clock,
    List<Stream<ProcessSignal>>? signalStreams,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final runner = ZestCliRunner(
      context: CliContext(
        workingDirectory: workingDirectory,
        stdoutSink: out,
        stderrSink: err,
        processRunner: processRunner,
        processStarter: processStarter,
        httpGetText: httpGetText,
        clock: clock,
        signalStreams: signalStreams,
      ),
    );
    final code = await runner.run(args);
    return (code, out.toString(), err.toString());
  }

  group('ZestCliRunner global flags and dispatch', () {
    test('supports --help, --version, unknown command, and bin/zest.dart',
        () async {
      final (helpCode, helpOut, _) = await invokeCli(<String>['--help']);
      expect(helpCode, equals(0));
      expect(helpOut, contains('create'));
      expect(helpOut, contains('make:controller'));
      expect(helpOut, contains('serve'));
      expect(helpOut, contains('build'));
      expect(helpOut, contains('sdk:flutter'));

      final (verCode, verOut, _) = await invokeCli(<String>['--version']);
      expect(verCode, equals(0));
      expect(verOut.trim(), equals('zest ${ZestCliRunner.cliVersion}'));

      final (shortVerCode, shortVerOut, _) = await invokeCli(<String>['-v']);
      expect(shortVerCode, equals(0));
      expect(shortVerOut.trim(), equals('zest ${ZestCliRunner.cliVersion}'));

      final (badCode, _, badErr) = await invokeCli(<String>['nonexistent']);
      expect(badCode, equals(CliExitCode.usageError));
      expect(badErr, contains('Unknown command "nonexistent"'));

      final (flagCode, _, flagErr) = await invokeCli(<String>['--unknown']);
      expect(flagCode, equals(CliExitCode.usageError));
      expect(flagErr, contains('Unknown global option "--unknown"'));

      // Smoke-test compiled/script entrypoint `bin/zest.dart`.
      final procResult = await Process.run(
        Platform.resolvedExecutable,
        <String>['run', 'bin/zest.dart', '--version'],
      );
      expect(procResult.exitCode, equals(0));
      expect(
        '${procResult.stdout}'.trim(),
        equals('zest ${ZestCliRunner.cliVersion}'),
      );
    });
  });

  group('zest create command', () {
    test('rejects invalid package names', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('zest_cli_invalid_');
      addTearDown(() => tempDir.delete(recursive: true));

      for (final invalid in <String>['MyApp', '123app', 'bad-name', 'class']) {
        final (code, _, err) = await invokeCli(
          <String>['create', invalid],
          workingDirectory: tempDir.path,
        );
        expect(code, equals(CliExitCode.usageError));
        expect(err, contains('Invalid project name'));
      }
    });

    test('scaffolds project files and prevents overwrite without --force',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_create_');
      addTearDown(() => tempDir.delete(recursive: true));

      final (code, out, err) = await invokeCli(
        <String>['create', 'my_api'],
        workingDirectory: tempDir.path,
      );
      expect(code, equals(0), reason: err);
      expect(out, contains('Created Zest project "my_api"'));

      final projectRoot = p.join(tempDir.path, 'my_api');
      for (final relPath in <String>[
        'pubspec.yaml',
        'analysis_options.yaml',
        '.env.example',
        '.gitignore',
        'bin/server.dart',
        'lib/controllers/home_controller.dart',
        'lib/models/greeting_dto.dart',
        'test/server_test.dart',
      ]) {
        expect(
          File(p.join(projectRoot, relPath)).existsSync(),
          isTrue,
          reason: 'Expected scaffolded file "$relPath"',
        );
      }

      expect(
        Directory(p.join(projectRoot, 'lib', 'controllers')).existsSync(),
        isTrue,
      );
      expect(
        Directory(p.join(projectRoot, 'lib', 'models')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(projectRoot, 'pubspec.yaml')).readAsStringSync(),
        contains('name: my_api'),
      );

      // Re-running without --force fails without clobbering existing files.
      final (dupCode, _, dupErr) = await invokeCli(
        <String>['create', 'my_api'],
        workingDirectory: tempDir.path,
      );
      expect(dupCode, isNonZero);
      expect(dupErr, contains('--force'));

      // Re-running with --force succeeds cleanly.
      final (forceCode, _, _) = await invokeCli(
        <String>['create', 'my_api', '--force'],
        workingDirectory: tempDir.path,
      );
      expect(forceCode, equals(0));
    });
  });

  group('zest make:* code generators', () {
    test(
        'generates controller, model, and timestamped migration with proper casing',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_make_');
      addTearDown(() => tempDir.delete(recursive: true));

      final fixedTime = DateTime.utc(2026, 11, 30, 14, 15, 9);

      // 1. make:controller
      final (ctrlCode, _, ctrlErr) = await invokeCli(
        <String>['make:controller', 'order_item'],
        workingDirectory: tempDir.path,
      );
      expect(ctrlCode, equals(0), reason: ctrlErr);
      final ctrlFile = File(
        p.join(
            tempDir.path, 'lib', 'controllers', 'order_item_controller.dart'),
      );
      expect(ctrlFile.existsSync(), isTrue);
      final ctrlSource = ctrlFile.readAsStringSync();
      expect(ctrlSource, contains('class OrderItemController'));
      expect(ctrlSource, contains("router.group('/order_items'"));

      // Avoids overwriting controller without --force.
      final (ctrlDup, _, dupErr) = await invokeCli(
        <String>['make:controller', 'OrderItemController'],
        workingDirectory: tempDir.path,
      );
      expect(ctrlDup, isNonZero);
      expect(dupErr, contains('--force'));

      // 2. make:model
      final (modelCode, _, modelErr) = await invokeCli(
        <String>['make:model', 'UserProfile'],
        workingDirectory: tempDir.path,
      );
      expect(modelCode, equals(0), reason: modelErr);
      final modelFile =
          File(p.join(tempDir.path, 'lib', 'models', 'user_profile.dart'));
      expect(modelFile.existsSync(), isTrue);
      final modelSource = modelFile.readAsStringSync();
      expect(modelSource, contains('class UserProfile with ZestModel'));
      expect(modelSource, contains('factory UserProfile.fromJson('));
      expect(modelSource, contains('Map<String, dynamic> toJson()'));
      expect(modelSource, contains('ValidationResult validate()'));

      // 3. make:migration
      final (migCode, _, migErr) = await invokeCli(
        <String>['make:migration', 'create_users_table'],
        workingDirectory: tempDir.path,
        clock: () => fixedTime,
      );
      expect(migCode, equals(0), reason: migErr);
      final migFile = File(
        p.join(
          tempDir.path,
          'migrations',
          '20261130141509_create_users_table.dart',
        ),
      );
      expect(migFile.existsSync(), isTrue);
      final migSource = migFile.readAsStringSync();
      expect(
        migSource,
        contains('class CreateUsersTableMigration implements Migration'),
      );
      expect(
        migSource,
        contains("String get id => '20261130141509_create_users_table';"),
      );
      expect(migSource, contains('Future<void> up(SqlConnection conn)'));
      expect(migSource, contains('Future<void> down(SqlConnection conn)'));
    });
  });

  group('zest build, serve, and sdk:flutter commands', () {
    test(
        'zest build invokes dart compile with exact exe / aot-snapshot arguments',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_build_');
      addTearDown(() => tempDir.delete(recursive: true));

      final entryFile = File(p.join(tempDir.path, 'bin', 'server.dart'));
      await entryFile.parent.create(recursive: true);
      await entryFile.writeAsString('void main() {}');

      final calls = <(String, List<String>, String?)>[];
      Future<ProcessResult> fakeRunner(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
      }) async {
        calls.add((exe, args, workingDirectory));
        return ProcessResult(1, 0, 'Compiled cleanly.', '');
      }

      final (exeCode, exeOut, _) = await invokeCli(
        <String>[
          'build',
          '--entry',
          'bin/server.dart',
          '--output',
          'build/my_srv',
          '--target',
          'exe',
        ],
        workingDirectory: tempDir.path,
        processRunner: fakeRunner,
      );
      expect(exeCode, equals(0));
      expect(exeOut, contains('Build succeeded:'));
      expect(calls, hasLength(1));
      expect(calls.first.$1, equals(Platform.resolvedExecutable));
      expect(
        calls.first.$2,
        equals(<String>[
          'compile',
          'exe',
          'bin/server.dart',
          '-o',
          'build/my_srv',
        ]),
      );

      final (aotCode, _, _) = await invokeCli(
        <String>[
          'build',
          '--target',
          'aot-snapshot',
          '-o',
          'build/server.aot',
        ],
        workingDirectory: tempDir.path,
        processRunner: fakeRunner,
      );
      expect(aotCode, equals(0));
      expect(
        calls.last.$2,
        equals(<String>[
          'compile',
          'aot-snapshot',
          'bin/server.dart',
          '-o',
          'build/server.aot',
        ]),
      );

      // Invalid target returns usageError.
      final (badTarget, _, _) = await invokeCli(
        <String>['build', '--target', 'wasm'],
        workingDirectory: tempDir.path,
        processRunner: fakeRunner,
      );
      expect(badTarget, equals(CliExitCode.usageError));
    });

    test('zest serve passes PORT and exits cleanly on signal', () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_serve_');
      addTearDown(() => tempDir.delete(recursive: true));

      final entryFile = File(p.join(tempDir.path, 'bin', 'server.dart'));
      await entryFile.parent.create(recursive: true);
      await entryFile.writeAsString('void main() {}');

      final spawned = <_FakeProcess>[];
      final signalCtrl = StreamController<ProcessSignal>.broadcast();
      addTearDown(signalCtrl.close);

      final serveFuture = invokeCli(
        <String>['serve', '--entry', 'bin/server.dart', '--port', '9091'],
        workingDirectory: tempDir.path,
        signalStreams: <Stream<ProcessSignal>>[signalCtrl.stream],
        processStarter: (
          String exe,
          List<String> args, {
          String? workingDirectory,
          Map<String, String>? environment,
        }) async {
          final proc = _FakeProcess(exe, args, environment: environment);
          spawned.add(proc);
          return proc;
        },
      );

      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(spawned, hasLength(1));
      expect(
        spawned.single.arguments,
        equals(<String>['run', 'bin/server.dart']),
      );
      expect(spawned.single.environment?['PORT'], equals('9091'));

      signalCtrl.add(ProcessSignal.sigint);
      final (code, _, _) = await serveFuture;
      expect(code, equals(0));
      expect(spawned.single.killSignals, isNotEmpty);
    });

    test('zest serve --watch restarts child on .dart file change in lib/',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_watch_');
      addTearDown(() => tempDir.delete(recursive: true));

      final entryFile = File(p.join(tempDir.path, 'bin', 'server.dart'));
      await entryFile.parent.create(recursive: true);
      await entryFile.writeAsString('void main() {}');

      final libFile = File(p.join(tempDir.path, 'lib', 'routes.dart'));
      await libFile.parent.create(recursive: true);
      await libFile.writeAsString('void routes() {}');

      final spawned = <_FakeProcess>[];
      final signalCtrl = StreamController<ProcessSignal>.broadcast();
      addTearDown(signalCtrl.close);

      final out = StringBuffer();
      final err = StringBuffer();
      final runner = ZestCliRunner(
        context: CliContext(
          workingDirectory: tempDir.path,
          stdoutSink: out,
          stderrSink: err,
          signalStreams: <Stream<ProcessSignal>>[signalCtrl.stream],
          processStarter: (
            String exe,
            List<String> args, {
            String? workingDirectory,
            Map<String, String>? environment,
          }) async {
            final proc = _FakeProcess(exe, args, environment: environment);
            spawned.add(proc);
            return proc;
          },
        ),
      );

      final serveFuture = runner.run(<String>['serve', '--watch']);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(spawned, hasLength(1));

      // Trigger a file modification in lib/ and wait past the 250ms debounce.
      await libFile.writeAsString('void routes() { /* edited */ }');
      for (var i = 0; i < 30 && spawned.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      expect(spawned.length, greaterThanOrEqualTo(2));
      expect(spawned.first.killSignals, isNotEmpty);
      expect(out.toString(), contains('Change detected'));

      signalCtrl.add(ProcessSignal.sigint);
      final code = await serveFuture;
      expect(code, equals(0));
    });

    test('zest sdk:flutter fetches OpenAPI spec and writes Flutter SDK files',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('zest_cli_sdk_');
      addTearDown(() => tempDir.delete(recursive: true));

      final doc = OpenApiGenerator(
        info: const OpenApiInfo(title: 'CLI Demo API', version: '1.0.0'),
        routes: <OpenApiRouteMeta>[
          OpenApiRouteMeta(
            method: 'GET',
            path: '/pings/:id',
            operationId: 'getPing',
            responseSchema: ZestSchema(<String, List<FieldRule>>{
              'ok': <FieldRule>[Rules.required(), Rules.isBool()],
            }),
            responseSchemaName: 'PingDto',
          ),
        ],
      ).build();

      final (code, out, err) = await invokeCli(
        <String>[
          'sdk:flutter',
          '--url',
          'http://localhost:8080/openapi.json',
          '--out',
          'generated_sdk',
          '--package',
          'demo_sdk',
        ],
        workingDirectory: tempDir.path,
        httpGetText: (_) async => jsonEncode(doc.toJsonMap()),
      );
      expect(code, equals(0), reason: err);
      expect(out, contains('Generated Flutter SDK "demo_sdk"'));
      expect(
        File(p.join(tempDir.path, 'generated_sdk', 'lib', 'demo_sdk.dart'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(p.join(tempDir.path, 'generated_sdk', 'lib', 'src', 'models',
                'ping_dto.dart'))
            .existsSync(),
        isTrue,
      );
    });
  });
}
