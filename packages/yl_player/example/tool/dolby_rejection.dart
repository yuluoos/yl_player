// Offline ERR-09 probe. Stage the original files only in a disposable example
// checkout, as described in tool/dolby_reference/README.md.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

const _timeout = Duration(seconds: 20);
const _originals = {
  'p5': '87fe0115f3002a621d2380a9f91852ef91a15854a446efe26de8744f77ef5346',
  'p81': '5f9e9b1a6892853f95cad06a0c104bd0d857580ea0ea52bca2ef2034c1e11334',
  'p84': 'd81d4c17958946796f30ca28a57776cee187a421649058767c8496cbc1e469bf',
};

Future<void> _stage(String name, File file) async {
  final data = await rootBundle.load(
    'assets/test_media/format_matrix/$name.mp4',
  );
  await file.writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
  final expected = _originals[name];
  if (expected != null &&
      (await sha256.bind(file.openRead()).first).toString() != expected) {
    throw StateError('Unexpected original');
  }
}

Future<void> _observe(YlPlayerController player, String name) async {
  final dir = await Directory.systemTemp.createTemp('yl-private-path-');
  final file = File('${dir.path}/private-fixture.mp4');
  final events = <YlPlayerEvent>[];
  final subscription = player.events.listen(events.add);
  try {
    await _stage(name, file);
    var stage = 'load';
    YlFailure? failure;
    try {
      final session = await player
          .load(YlFileSource(file.path))
          .timeout(_timeout);
      stage = 'ready';
      await session.ready.timeout(_timeout);
      stage = 'play';
      await session.play().timeout(_timeout);
      stage = 'frame';
      await session.firstFrame.timeout(_timeout);
      stage = 'advance';
      if (player.state.timeline.position.inMilliseconds < 500) {
        await player.states
            .firstWhere(
              (s) =>
                  s.timeline.position.inMilliseconds >= 500 ||
                  s.failure != null,
            )
            .timeout(_timeout);
      }
    } on YlPlayerException catch (error) {
      failure = error.failure;
    }
    // Let queued callbacks reach the public state before testing for a
    // forbidden base-layer frame or a retry.
    await Future<void>.delayed(const Duration(milliseconds: 350));
    final state = player.state;
    failure ??= state.failure;
    final message = failure?.message;
    final result = {
      'input': name,
      'stage': stage,
      'positionMs': state.timeline.position.inMilliseconds,
      'frames': events.whereType<YlFirstFrameEvent>().length,
      'presented': player.isCurrentFramePresented,
      'retries': events.whereType<YlRetryScheduledEvent>().length,
      'code': failure?.code,
      'scope': failure?.scope.name,
      'category': failure?.category.name,
      'retryable': failure?.retryable,
      'id': failure?.diagnosticId,
      'guidance': message?.contains('Dolby Vision'),
      'redacted':
          message == null ||
          !message.contains('private-') && !message.contains(dir.path),
      'consistent':
          (state.failure == null || state.failure == failure) &&
          events.whereType<YlPlaybackFailedEvent>().every(
            (e) => e.failure == failure,
          ),
    };
    debugPrintSynchronously('YL_DV_CASE ${jsonEncode(result)}');
  } finally {
    await subscription.cancel();
    await player.stop().timeout(_timeout);
    await dir.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final player = await YlPlayerController.create(
      options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
    ).timeout(_timeout);
    try {
      await player.setVolume(0);
      runApp(
        Directionality(
          textDirection: TextDirection.ltr,
          child: YlPlayerView(controller: player),
        ),
      );
      await WidgetsBinding.instance.endOfFrame;
      for (final name in [
        'mp4-avc-aac',
        if (Platform.isAndroid) 'p5',
        'p81',
        'p84',
        'truncated',
        'mp4-avc-aac',
      ]) {
        await _observe(player, name);
      }
    } finally {
      await player.dispose().timeout(_timeout);
    }
    debugPrintSynchronously('YL_DV_COMPLETE');
  } on Object catch (error) {
    debugPrintSynchronously('YL_DV_ERROR ${error.runtimeType}');
  }
}
