import 'package:flutter/widgets.dart';
import 'package:yl_player_android/yl_player_android.dart';
import 'package:yl_player_source_resolver/yl_player_source_resolver.dart';

Future<void> main() async {
  YlPlayerAndroid.registerWith();
  // Keep the native bindings reachable in AOT. No request leaves the host.
  final resolver = YlScriptResolver();
  try {
    final source = await resolver
        .resolveSource(
          'function main() { return {url: "https://fixture.invalid/live"}; }',
        )
        .result;
    if (source.uri.host != 'fixture.invalid') {
      throw StateError('Unexpected resolver result');
    }
  } finally {
    await resolver.dispose();
  }
  runApp(const SizedBox.shrink());
}
