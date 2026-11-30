import 'dart:io';

import 'package:path/path.dart' as p;

import '../cli_runner.dart';

/// Compiles a Zest backend entrypoint into an AOT native executable or snapshot
/// (`zest build [--entry bin/server.dart] [--output build/server] [--target exe|aot-snapshot]`).
class BuildCommand implements ZestCliCommand {
  @override
  String get name => 'build';

  @override
  String get description =>
      'Compile a Zest server into a standalone AOT binary or snapshot.';

  @override
  String get usage => '''
Compile a Zest application with `dart compile`.

Usage: zest build [options]

Options:
  -e, --entry <path>     Dart entrypoint (default: bin/server.dart)
  -o, --output <path>    Output artifact path (default: build/server)
  -t, --target <target>  Compilation target: exe | aot-snapshot (default: exe)
  -h, --help             Show usage information
''';

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'help'},
      optionAliases: const <String, String>{
        'e': 'entry',
        'o': 'output',
        't': 'target',
        'h': 'help',
      },
    );

    final entry = parsed.option('entry') ?? 'bin/server.dart';
    final target = (parsed.option('target') ?? 'exe').trim().toLowerCase();
    if (target != 'exe' && target != 'aot-snapshot') {
      throw CliUsageException(
        'Invalid build target "$target". Supported targets: exe, aot-snapshot.',
      );
    }

    final defaultOutput = target == 'exe'
        ? (Platform.isWindows
            ? p.join('build', 'server.exe')
            : p.join('build', 'server'))
        : p.join('build', 'server.aot');
    final output = parsed.option('output') ?? defaultOutput;

    final entryPath = context.resolvePath(entry);
    if (!await File(entryPath).exists()) {
      throw CliUsageException(
        'Build entrypoint "$entryPath" not found.',
        exitCode: CliExitCode.softwareError,
      );
    }

    final outputPath = context.resolvePath(output);
    await File(outputPath).parent.create(recursive: true);

    context.writeln('[zest] Compiling $entry ($target) -> $output...');
    final result = await context.processRunner(
      Platform.resolvedExecutable,
      <String>['compile', target, entry, '-o', output],
      workingDirectory: context.workingDirectory,
    );

    final stdoutText = '${result.stdout}'.trim();
    if (stdoutText.isNotEmpty) {
      context.writeln(stdoutText);
    }
    final stderrText = '${result.stderr}'.trim();
    if (stderrText.isNotEmpty) {
      context.errorln(stderrText);
    }

    if (result.exitCode != 0) {
      return result.exitCode;
    }

    context.writeln('[zest] Build succeeded: $outputPath');
    return CliExitCode.success;
  }
}
