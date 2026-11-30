import 'dart:io';

import 'package:zest/cli.dart';

Future<void> main(List<String> args) async {
  final runner = ZestCliRunner();
  exitCode = await runner.run(args);
}
