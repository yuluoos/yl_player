import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

typedef FocusCommand = Future<void> Function(String request, String expected);

/// The instrumentation peer runs under a different UID on this device.
Future<FocusCommand> connectFocusPeer() async {
  late final Socket peer;
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final random = Random.secure();
  final token = List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  try {
    debugPrint('YL_AUDIO_FOCUS_PEER port=${server.port} token=$token');
    peer = await server.first.timeout(const Duration(seconds: 45));
  } finally {
    await server.close();
  }
  final replies = StreamIterator(
    peer
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter()),
  );
  var connected = false;
  Future<void> command(String request, String expected) async {
    final elapsed = Stopwatch()..start();
    peer.writeln(request);
    await peer.flush();
    final received = await replies.moveNext().timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        // A pending read cannot also consume the teardown acknowledgement.
        connected = false;
        throw TimeoutException('Audio focus peer did not acknowledge $request');
      },
    );
    expect(received, isTrue, reason: 'Peer disconnected during $request');
    expect(replies.current, expected);
    if (request == 'close') connected = false;
    debugPrint(
      'YL_FOCUS_COMMAND request=$request elapsedMs=${elapsed.elapsedMilliseconds}',
    );
  }

  addTearDown(() async {
    try {
      if (connected) await command('close', 'closed');
    } finally {
      peer.destroy();
      await replies.cancel();
    }
  });
  expect(await replies.moveNext().timeout(const Duration(seconds: 5)), isTrue);
  final hello = replies.current.split(' ');
  expect(hello.length, 3);
  expect(hello[0], token);
  expect(int.parse(hello[2]), isNot(pid));
  final status = await File('/proc/self/status').readAsString();
  final uid = int.parse(
    RegExp(r'^Uid:\s+(\d+)', multiLine: true).firstMatch(status)![1]!,
  );
  expect(int.parse(hello[1]), isNot(uid));
  connected = true;
  debugPrint('YL_FOCUS_IDENTITIES playerUid=$uid peerUid=${hello[1]}');
  return command;
}
