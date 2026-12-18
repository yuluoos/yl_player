import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../hook/build.dart' as hook;

void main() {
  test('native runtime tracks includes and supports macOS 12', () async {
    await testCodeBuildHook(
      mainMethod: hook.main,
      targetMacOSVersion: 13,
      check: (input, output) async {
        expect(
          output.dependencies,
          containsAll([
            input.packageRoot.resolve('src/yl_script_runtime.h'),
            input.packageRoot.resolve('src/cryptojs/crypto_js.inc'),
            input.packageRoot.resolve('src/quickjs/quickjs.h'),
          ]),
        );
        if (input.config.code.targetOS == OS.macOS) {
          final library = output.assets.code.single.file!;
          final result = await Process.run('xcrun', [
            'vtool',
            '-show-build',
            library.toFilePath(),
          ]);
          expect(result.exitCode, 0, reason: result.stderr.toString());
          expect(result.stdout, matches(RegExp(r'platform\s+MACOS\b')));
          expect(result.stdout, matches(RegExp(r'minos\s+12\.0\s')));
        }
      },
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
