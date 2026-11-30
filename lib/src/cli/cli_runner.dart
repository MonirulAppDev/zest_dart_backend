import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'commands/build_command.dart';
import 'commands/create_command.dart';
import 'commands/init_docker_command.dart';
import 'commands/make_command.dart';
import 'commands/sdk_command.dart';
import 'commands/serve_command.dart';

/// Standard exit codes returned by [ZestCliRunner] and [ZestCliCommand]s.
abstract final class CliExitCode {
  /// Successful command completion.
  static const int success = 0;

  /// General runtime / IO / compilation failure.
  static const int softwareError = 1;

  /// Invalid CLI syntax, unknown command, or invalid arguments (`EX_USAGE`).
  static const int usageError = 64;
}

/// Exception raised by commands or parsers for user-facing CLI usage errors.
@immutable
class CliUsageException implements Exception {
  /// Creates a [CliUsageException].
  const CliUsageException(this.message,
      {this.exitCode = CliExitCode.usageError});

  /// Descriptive user-facing error message.
  final String message;

  /// Suggested CLI exit code.
  final int exitCode;

  @override
  String toString() => message;
}

/// Abstract process handle returned by [CliProcessStarter] for dev serving and
/// test mocking.
abstract interface class CliManagedProcess {
  /// Child standard output byte stream.
  Stream<List<int>> get stdout;

  /// Child standard error byte stream.
  Stream<List<int>> get stderr;

  /// Future resolving to the child process exit code.
  Future<int> get exitCode;

  /// Sends [signal] to terminate the child process.
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

final class _DartIoManagedProcess implements CliManagedProcess {
  _DartIoManagedProcess(this._process);

  final Process _process;

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

/// Injectable synchronous-style subprocess runner (`dart compile`, etc.).
typedef CliProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
});

/// Injectable long-running child process starter (`dart run ...`).
typedef CliProcessStarter = Future<CliManagedProcess> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
});

/// Injectable HTTP text fetcher used by `sdk:flutter` when fetching OpenAPI
/// JSON specs from `--url`.
typedef CliHttpGetText = Future<String> Function(Uri uri);

/// Parsed CLI options and positional arguments for a single command invocation.
@immutable
class CliParsedArgs {
  /// Parses [args] using optional [booleanFlags] and [optionAliases].
  factory CliParsedArgs.parse(
    List<String> args, {
    Set<String> booleanFlags = const <String>{},
    Map<String, String> optionAliases = const <String, String>{},
  }) {
    final options = <String, String>{};
    final flags = <String>{};
    final positional = <String>[];
    var restArePositional = false;

    for (var i = 0; i < args.length; i++) {
      final token = args[i];
      if (restArePositional) {
        positional.add(token);
        continue;
      }
      if (token == '--') {
        restArePositional = true;
        continue;
      }
      if (token.startsWith('--') && token.length > 2) {
        final raw = token.substring(2);
        final eqIndex = raw.indexOf('=');
        if (eqIndex != -1) {
          final key = raw.substring(0, eqIndex);
          final value = raw.substring(eqIndex + 1);
          options[key] = value;
          continue;
        }
        if (booleanFlags.contains(raw)) {
          flags.add(raw);
          continue;
        }
        if (i + 1 >= args.length) {
          throw CliUsageException('Option "--$raw" requires a value.');
        }
        options[raw] = args[++i];
        continue;
      }
      if (token.startsWith('-') && token.length > 1) {
        final shortKey = token.substring(1);
        final resolved = optionAliases[shortKey] ?? shortKey;
        if (booleanFlags.contains(resolved)) {
          flags.add(resolved);
          continue;
        }
        if (i + 1 >= args.length) {
          throw CliUsageException('Option "-$shortKey" requires a value.');
        }
        options[resolved] = args[++i];
        continue;
      }
      positional.add(token);
    }

    return CliParsedArgs._(
      options: Map<String, String>.unmodifiable(options),
      flags: Set<String>.unmodifiable(flags),
      positional: List<String>.unmodifiable(positional),
    );
  }

  const CliParsedArgs._({
    required this.options,
    required this.flags,
    required this.positional,
  });

  /// Key-value options (`--port 8080` or `--port=8080`).
  final Map<String, String> options;

  /// Boolean flags (`--watch`, `--force`, `--help`, `--version`).
  final Set<String> flags;

  /// Positional arguments in order.
  final List<String> positional;

  /// Returns `true` if [name] was set as a boolean flag.
  bool hasFlag(String name) => flags.contains(name);

  /// Returns the option value for [name], or `null` if absent.
  String? option(String name) => options[name];
}

/// Execution context shared across all Zest CLI commands, supporting mocked
/// streams, clocks, working directories, HTTP fetchers, and child processes.
class CliContext {
  /// Creates a [CliContext].
  CliContext({
    String? workingDirectory,
    StringSink? stdoutSink,
    StringSink? stderrSink,
    CliProcessRunner? processRunner,
    CliProcessStarter? processStarter,
    CliHttpGetText? httpGetText,
    DateTime Function()? clock,
    Iterable<Stream<ProcessSignal>>? signalStreams,
  })  : workingDirectory = workingDirectory ?? Directory.current.path,
        out = stdoutSink ?? stdout,
        err = stderrSink ?? stderr,
        processRunner = processRunner ?? _defaultProcessRunner,
        processStarter = processStarter ?? _defaultProcessStarter,
        httpGetText = httpGetText ?? _defaultHttpGetText,
        clock = clock ?? DateTime.now,
        signalStreams = signalStreams?.toList(growable: false);

  /// Root working directory for file generation, builds, and serving.
  final String workingDirectory;

  /// Standard output sink.
  final StringSink out;

  /// Standard error sink.
  final StringSink err;

  /// Subprocess runner (`dart compile`, etc.).
  final CliProcessRunner processRunner;

  /// Long-running child process starter (`dart run ...`).
  final CliProcessStarter processStarter;

  /// HTTP client callback fetching UTF-8 response body text for `sdk:flutter`.
  final CliHttpGetText httpGetText;

  /// Clock used for migration timestamps.
  final DateTime Function() clock;

  /// Optional custom OS signal streams for deterministic serve testing.
  final List<Stream<ProcessSignal>>? signalStreams;

  /// Writes [line] to [out].
  void writeln([String line = '']) => out.writeln(line);

  /// Writes error [line] to [err].
  void errorln(String line) => err.writeln(line);

  /// Resolves [relativeOrAbsolute] relative to [workingDirectory].
  String resolvePath(String relativeOrAbsolute) {
    return p.isAbsolute(relativeOrAbsolute)
        ? p.normalize(relativeOrAbsolute)
        : p.normalize(p.join(workingDirectory, relativeOrAbsolute));
  }

  /// Writes [content] to [targetPath], refusing to overwrite existing files
  /// unless [force] is `true`.
  Future<void> writeFileSafely(
    String targetPath,
    String content, {
    bool force = false,
  }) async {
    final file = File(targetPath);
    if (await file.exists() && !force) {
      throw CliUsageException(
        'File already exists: "$targetPath". Pass --force to overwrite.',
        exitCode: CliExitCode.softwareError,
      );
    }
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  static Future<ProcessResult> _defaultProcessRunner(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) {
    return Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
    );
  }

  static Future<CliManagedProcess> _defaultProcessStarter(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
    );
    return _DartIoManagedProcess(process);
  }

  static Future<String> _defaultHttpGetText(Uri uri) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(uri);
      final res = await req.close();
      final body = await utf8.decodeStream(res);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw CliUsageException(
          'HTTP ${res.statusCode} fetching $uri: $body',
          exitCode: CliExitCode.softwareError,
        );
      }
      return body;
    } finally {
      client.close(force: true);
    }
  }
}

/// Base contract implemented by each Zest CLI subcommand.
abstract interface class ZestCliCommand {
  /// Subcommand invocation name (e.g., `'create'`, `'make:controller'`).
  String get name;

  /// One-line summary printed in global CLI help.
  String get description;

  /// Detailed command usage string printed on `<command> --help`.
  String get usage;

  /// Executes this command with raw argument tail [args] and [context].
  Future<int> execute(List<String> args, CliContext context);
}

/// Main Zest CLI dispatcher supporting project scaffolding, code generation,
/// hot-reloading dev serving, OpenAPI Flutter SDK generation, and AOT builds.
class ZestCliRunner {
  /// Creates a [ZestCliRunner].
  ZestCliRunner({
    CliContext? context,
  }) : _context = context;

  /// Current Zest CLI version matching `package:zest`.
  static const String cliVersion = '0.1.0';

  final CliContext? _context;

  late final Map<String, ZestCliCommand> _commands = _buildCommands();

  Map<String, ZestCliCommand> _buildCommands() {
    final list = <ZestCliCommand>[
      CreateCommand(),
      MakeControllerCommand(),
      MakeModelCommand(),
      MakeMigrationCommand(),
      ServeCommand(),
      BuildCommand(),
      SdkFlutterCommand(),
      InitDockerCommand(),
    ];
    return <String, ZestCliCommand>{
      for (final cmd in list) cmd.name: cmd,
    };
  }

  /// Dispatches CLI [args] and returns a process exit code.
  Future<int> run(List<String> args) async {
    final ctx = _context ?? CliContext();

    if (args.isEmpty) {
      _printGlobalUsage(ctx);
      return CliExitCode.success;
    }

    final first = args.first;
    if (first == '--help' || first == '-h' || first == 'help') {
      if (args.length > 1) {
        final target = _commands[args[1]];
        if (target != null) {
          ctx.writeln(target.usage);
          return CliExitCode.success;
        }
      }
      _printGlobalUsage(ctx);
      return CliExitCode.success;
    }

    if (first == '--version' || first == '-v' || first == 'version') {
      ctx.writeln('zest $cliVersion');
      return CliExitCode.success;
    }

    if (first.startsWith('-')) {
      ctx.errorln('Unknown global option "$first".');
      ctx.errorln('Run "zest --help" to view available commands.');
      return CliExitCode.usageError;
    }

    final command = _commands[first];
    if (command == null) {
      ctx.errorln('Unknown command "$first".');
      ctx.errorln('Run "zest --help" to view available commands.');
      return CliExitCode.usageError;
    }

    final tail = args.sublist(1);
    if (tail.contains('--help') || tail.contains('-h')) {
      ctx.writeln(command.usage);
      return CliExitCode.success;
    }

    try {
      return await command.execute(tail, ctx);
    } on CliUsageException catch (error) {
      ctx.errorln(error.message);
      return error.exitCode;
    } catch (error) {
      ctx.errorln('Error: $error');
      return CliExitCode.softwareError;
    }
  }

  void _printGlobalUsage(CliContext ctx) {
    ctx.writeln(
        'Zest CLI v$cliVersion — High-performance Dart backend toolkit');
    ctx.writeln('');
    ctx.writeln('Usage: zest <command> [arguments]');
    ctx.writeln('');
    ctx.writeln('Global options:');
    ctx.writeln('  -h, --help       Show usage information');
    ctx.writeln('  -v, --version    Print CLI version');
    ctx.writeln('');
    ctx.writeln('Available commands:');
    for (final cmd in _commands.values) {
      ctx.writeln('  ${cmd.name.padRight(18)} ${cmd.description}');
    }
    ctx.writeln('');
    ctx.writeln('Run "zest <command> --help" for detailed command options.');
  }
}

/// Shared identifier validation and casing utilities for Zest CLI generators.
abstract final class CliNaming {
  static final RegExp _packagePattern = RegExp(r'^[a-z][a-z0-9_]*$');
  static final RegExp _identifierChars = RegExp(r'[a-zA-Z0-9]+');

  static const Set<String> _dartKeywords = <String>{
    'abstract',
    'as',
    'assert',
    'async',
    'await',
    'base',
    'break',
    'case',
    'catch',
    'class',
    'const',
    'continue',
    'covariant',
    'default',
    'deferred',
    'do',
    'dynamic',
    'else',
    'enum',
    'export',
    'extends',
    'extension',
    'external',
    'factory',
    'false',
    'final',
    'finally',
    'for',
    'function',
    'get',
    'hide',
    'if',
    'implements',
    'import',
    'in',
    'interface',
    'is',
    'late',
    'library',
    'mixin',
    'new',
    'null',
    'on',
    'operator',
    'part',
    'required',
    'rethrow',
    'return',
    'sealed',
    'set',
    'show',
    'static',
    'super',
    'switch',
    'sync',
    'this',
    'throw',
    'true',
    'try',
    'typedef',
    'var',
    'void',
    'while',
    'with',
    'yield',
  };

  /// Returns `true` when [name] is a valid Dart `snake_case` package
  /// identifier and not a reserved keyword.
  static bool isValidPackageName(String name) {
    return _packagePattern.hasMatch(name) && !_dartKeywords.contains(name);
  }

  /// Normalizes [raw] (`OrderItem`, `order-item`, `order_item`) to `snake_case`.
  static String toSnakeCase(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const CliUsageException('Name cannot be empty.');
    }
    final withUnderscores = trimmed
        .replaceAllMapped(
          RegExp(r'([a-z0-9])([A-Z])'),
          (Match m) => '${m[1]}_${m[2]}',
        )
        .replaceAll(RegExp(r'[^a-zA-Z0-9]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '')
        .toLowerCase();

    if (withUnderscores.isEmpty ||
        !RegExp(r'^[a-z]').hasMatch(withUnderscores)) {
      throw CliUsageException(
        'Invalid identifier "$raw": must start with an ASCII letter.',
      );
    }
    return withUnderscores;
  }

  /// Normalizes [raw] to `PascalCase` (`UpperCamelCase`).
  static String toPascalCase(String raw) {
    final snake = toSnakeCase(raw);
    final parts = _identifierChars
        .allMatches(snake)
        .map((Match m) => m.group(0)!)
        .toList();
    final buffer = StringBuffer();
    for (final part in parts) {
      buffer
        ..write(part[0].toUpperCase())
        ..write(part.substring(1));
    }
    return buffer.toString();
  }

  /// Strips an optional redundant [suffix] (case-insensitive) from [snake] if
  /// non-empty characters remain.
  static String stripSnakeSuffix(String snake, String suffix) {
    final suffixToken = '_${suffix.toLowerCase()}';
    if (snake.endsWith(suffixToken) && snake.length > suffixToken.length) {
      return snake.substring(0, snake.length - suffixToken.length);
    }
    return snake;
  }
}
