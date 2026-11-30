import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../cli_runner.dart';

/// Runs the local Zest server process with optional file-watching auto-restart
/// (`zest serve [--entry bin/server.dart] [--watch] [--port 8080]`).
class ServeCommand implements ZestCliCommand {
  /// Creates a [ServeCommand].
  ServeCommand({
    this.watchDebounce = const Duration(milliseconds: 250),
  });

  /// Debounce duration applied to file-system events when `--watch` is enabled.
  final Duration watchDebounce;

  @override
  String get name => 'serve';

  @override
  String get description =>
      'Run the Zest server locally with optional --watch auto-restart.';

  @override
  String get usage => '''
Run a Zest server entrypoint with optional hot-restart file watching.

Usage: zest serve [options]

Options:
  -e, --entry <path>    Dart server entrypoint (default: bin/server.dart)
  -p, --port <port>     Override PORT environment variable
  -w, --watch           Watch lib/, bin/, config/ (.dart, .env) and restart
  -h, --help            Show usage information
''';

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'watch', 'help'},
      optionAliases: const <String, String>{
        'e': 'entry',
        'p': 'port',
        'w': 'watch',
        'h': 'help',
      },
    );

    final entry = parsed.option('entry') ?? 'bin/server.dart';
    final entryPath = context.resolvePath(entry);
    if (!await File(entryPath).exists()) {
      throw CliUsageException(
        'Server entrypoint "$entryPath" not found.',
        exitCode: CliExitCode.softwareError,
      );
    }

    final portRaw = parsed.option('port');
    Map<String, String>? env;
    if (portRaw != null) {
      final port = int.tryParse(portRaw);
      if (port == null || port < 1 || port > 65535) {
        throw CliUsageException('Invalid port "$portRaw". Expected 1..65535.');
      }
      env = <String, String>{...Platform.environment, 'PORT': '$port'};
    }

    final session = _ServeSession(
      context: context,
      entry: entry,
      environment: env,
      watch: parsed.hasFlag('watch'),
      debounce: watchDebounce,
    );
    return session.run();
  }
}

final class _ServeSession {
  _ServeSession({
    required this.context,
    required this.entry,
    required this.environment,
    required this.watch,
    required this.debounce,
  });

  final CliContext context;
  final String entry;
  final Map<String, String>? environment;
  final bool watch;
  final Duration debounce;

  final List<StreamSubscription<FileSystemEvent>> _watchSubs =
      <StreamSubscription<FileSystemEvent>>[];
  final List<StreamSubscription<ProcessSignal>> _signalSubs =
      <StreamSubscription<ProcessSignal>>[];
  final Completer<int> _doneCompleter = Completer<int>();

  CliManagedProcess? _activeProcess;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  Timer? _debounceTimer;
  var _stopping = false;
  var _restarting = false;

  Future<int> run() async {
    _attachSignalHandlers();
    if (watch) {
      await _attachWatchers();
    }

    await _startChild();
    final exitCode = await _doneCompleter.future;
    await _cleanup();
    return exitCode;
  }

  Future<void> _startChild() async {
    if (_stopping) {
      return;
    }
    context.writeln('[zest] Starting $entry...');
    final proc = await context.processStarter(
      Platform.resolvedExecutable,
      <String>['run', entry],
      workingDirectory: context.workingDirectory,
      environment: environment,
    );
    _activeProcess = proc;

    _stdoutSub = proc.stdout.listen((List<int> chunk) {
      context.out.write(utf8.decode(chunk, allowMalformed: true));
    });
    _stderrSub = proc.stderr.listen((List<int> chunk) {
      context.err.write(utf8.decode(chunk, allowMalformed: true));
    });

    unawaited(
      proc.exitCode.then((int code) {
        if (_stopping || _restarting || !identical(_activeProcess, proc)) {
          return;
        }
        if (!watch) {
          if (!_doneCompleter.isCompleted) {
            _doneCompleter.complete(code);
          }
        } else {
          context.writeln(
            '[zest] Process exited with code $code. Waiting for file changes...',
          );
        }
      }),
    );
  }

  Future<void> _stopChild() async {
    final proc = _activeProcess;
    _activeProcess = null;

    await _stdoutSub?.cancel();
    _stdoutSub = null;
    await _stderrSub?.cancel();
    _stderrSub = null;

    if (proc == null) {
      return;
    }

    proc.kill(ProcessSignal.sigterm);
    try {
      await proc.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
    }
  }

  Future<void> _restartChild(String changedPath) async {
    if (_stopping || _restarting) {
      return;
    }
    _restarting = true;
    try {
      final rel = p.relative(changedPath, from: context.workingDirectory);
      context.writeln('[zest] Change detected in $rel, restarting...');
      await _stopChild();
      if (!_stopping) {
        await _startChild();
      }
    } finally {
      _restarting = false;
    }
  }

  Future<void> _attachWatchers() async {
    const folders = <String>['lib', 'bin', 'config'];
    for (final folder in folders) {
      final dir = Directory(context.resolvePath(folder));
      if (!await dir.exists()) {
        continue;
      }
      final sub = dir.watch(recursive: true).listen(
        (FileSystemEvent event) {
          if (_isRelevantFile(event.path)) {
            _scheduleRestart(event.path);
          }
        },
      );
      _watchSubs.add(sub);
    }

    final rootDir = Directory(context.workingDirectory);
    final rootSub = rootDir.watch(recursive: false).listen(
      (FileSystemEvent event) {
        final base = p.basename(event.path);
        if (base == '.env' || base.startsWith('.env.')) {
          _scheduleRestart(event.path);
        }
      },
    );
    _watchSubs.add(rootSub);
  }

  void _scheduleRestart(String changedPath) {
    if (_stopping) {
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () {
      unawaited(_restartChild(changedPath));
    });
  }

  void _attachSignalHandlers() {
    final streams = context.signalStreams ??
        <Stream<ProcessSignal>>[
          ProcessSignal.sigint.watch(),
          if (!Platform.isWindows) ProcessSignal.sigterm.watch(),
        ];
    for (final stream in streams) {
      final sub = stream.listen((_) {
        unawaited(_shutdown());
      });
      _signalSubs.add(sub);
    }
  }

  Future<void> _shutdown() async {
    if (_stopping) {
      return;
    }
    _stopping = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    await _stopChild();
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete(CliExitCode.success);
    }
  }

  Future<void> _cleanup() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    for (final sub in _watchSubs) {
      await sub.cancel();
    }
    _watchSubs.clear();
    for (final sub in _signalSubs) {
      await sub.cancel();
    }
    _signalSubs.clear();
    await _stopChild();
  }

  static bool _isRelevantFile(String filePath) {
    final lower = filePath.toLowerCase();
    final base = p.basename(lower);
    return lower.endsWith('.dart') ||
        base == '.env' ||
        base.startsWith('.env.');
  }
}
