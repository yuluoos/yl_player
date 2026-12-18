import 'package:code_assets/code_assets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../hook/build.dart' as hook;

void main() {
  test('native runtime rebuilds when included files change', () async {
    await testCodeBuildHook(
      mainMethod: hook.main,
      check: (input, output) {
        expect(
          output.dependencies,
          containsAll([
            input.packageRoot.resolve('src/yl_script_runtime.h'),
            input.packageRoot.resolve('src/cryptojs/crypto_js.inc'),
            input.packageRoot.resolve('src/quickjs/quickjs.h'),
          ]),
        );
      },
    );
  });
}
