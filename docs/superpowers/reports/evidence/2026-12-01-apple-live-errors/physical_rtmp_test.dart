import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:path_provider/path_provider.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'rtmp_playback_test.dart' as suite;

// On a phone, "localhost" belongs to the phone. Pair each reader with an
// already-connected USB stream to the matching fixture port on the Mac.
Future<List<ServerSocket>> listenOnUSB(int fixturePort, int usbPort) async {
  final usb = await ServerSocket.bind(InternetAddress.loopbackIPv4, usbPort);
  final waiting = StreamIterator(usb);
  final fixture = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    fixturePort,
  );
  Future<void> relay(Socket source, Socket target) async {
    try {
      await target.addStream(source);
      await target.flush();
    } on SocketException {
      /* The fault matrix intentionally closes active streams. */
    } finally {
      source.destroy();
      target.destroy();
    }
  }

  unawaited(() async {
    await for (final client in fixture) {
      if (!await waiting.moveNext()) {
        client.destroy();
        break;
      }
      final link = waiting.current;
      link.add([1]);
      await link.flush();
      unawaited(relay(client, link));
      unawaited(relay(link, client));
    }
  }());
  return [usb, fixture];
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (const bool.fromEnvironment('writeFixtureReceipt')) {
    unawaited(
      binding.allTestsPassed.future.then((passed) async {
        final cases = binding.results.map(
          (key, value) => MapEntry(key, value.toString()),
        );
        final file = File(
          '${(await getApplicationDocumentsDirectory()).path}/rtmp-physical.json',
        );
        await file.writeAsString(
          jsonEncode({'passed': passed, 'cases': cases}),
          flush: true,
        );
        exit(passed ? 0 : 1);
      }),
    );
  }
  final servers = <ServerSocket>[];
  setUpAll(() async {
    servers.addAll(await listenOnUSB(19351, 19451));
    servers.addAll(await listenOnUSB(19352, 19452));
  });
  tearDownAll(() async {
    for (final server in servers.reversed) {
      await server.close();
    }
  });
  suite.main();
}
