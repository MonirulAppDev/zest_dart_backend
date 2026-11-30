import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../sdk/flutter_sdk_generator.dart';
import '../cli_runner.dart';

/// Generates a type-safe Dart/Flutter client SDK from a live Zest OpenAPI URL
/// or local JSON file (`zest sdk:flutter`).
class SdkFlutterCommand implements ZestCliCommand {
  @override
  String get name => 'sdk:flutter';

  @override
  String get description =>
      'Generate a typed Flutter/Dart client SDK from an OpenAPI 3.0 spec.';

  @override
  String get usage => '''
Generate a typed Flutter/Dart client SDK from OpenAPI 3.0 JSON.

Usage: zest sdk:flutter [options]

Options:
  -u, --url <uri>          OpenAPI spec URL (default: http://localhost:8080/openapi.json)
      --file <path>        Read OpenAPI spec from local JSON file instead of URL
  -o, --out <dir>          Output directory (default: sdk/flutter_client)
      --package <name>     Generated package name (default: zest_client)
      --client <name>      Generated client class name (default: ZestApiClient)
      --base-url <url>     Fallback baseUrl in client constructor
  -f, --force              Overwrite existing SDK files
  -h, --help               Show usage information
''';

  @override
  Future<int> execute(List<String> args, CliContext context) async {
    final parsed = CliParsedArgs.parse(
      args,
      booleanFlags: const <String>{'force', 'help'},
      optionAliases: const <String, String>{
        'u': 'url',
        'o': 'out',
        'f': 'force',
        'h': 'help',
      },
    );

    final filePathOption = parsed.option('file');
    final urlOption =
        parsed.option('url') ?? 'http://localhost:8080/openapi.json';
    final outDirOption =
        parsed.option('out') ?? p.join('sdk', 'flutter_client');
    final packageName = parsed.option('package') ?? 'zest_client';
    final clientClassName = parsed.option('client') ?? 'ZestApiClient';
    final baseUrlPlaceholder =
        parsed.option('base-url') ?? 'http://localhost:8080';
    final force = parsed.hasFlag('force');

    final String rawSpec;
    if (filePathOption != null) {
      final specFile = File(context.resolvePath(filePathOption));
      if (!await specFile.exists()) {
        throw CliUsageException(
          'OpenAPI spec file "${specFile.path}" not found.',
          exitCode: CliExitCode.softwareError,
        );
      }
      rawSpec = await specFile.readAsString();
    } else {
      final uri = Uri.tryParse(urlOption);
      if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
        throw CliUsageException('Invalid OpenAPI URL "$urlOption".');
      }
      rawSpec = await context.httpGetText(uri);
    }

    final Map<String, dynamic> specMap;
    try {
      final decoded = jsonDecode(rawSpec);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected a JSON object.');
      }
      specMap = decoded;
    } on FormatException catch (error) {
      throw CliUsageException(
        'Invalid OpenAPI JSON payload: ${error.message}',
        exitCode: CliExitCode.softwareError,
      );
    }

    final generator = FlutterSdkGenerator(
      config: FlutterSdkConfig(
        packageName: packageName,
        clientClassName: clientClassName,
        baseUrlPlaceholder: baseUrlPlaceholder,
      ),
    );
    final files = generator.generate(specMap);
    final outRoot = context.resolvePath(outDirOption);

    for (final generated in files) {
      await context.writeFileSafely(
        p.join(outRoot, generated.path),
        generated.content,
        force: force,
      );
    }

    context.writeln(
      'Generated Flutter SDK "$packageName" (${files.length} files) at $outRoot',
    );
    return CliExitCode.success;
  }
}
