// Runs inside a minified Release host, without a test binding or VM service.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

const _timeout = Duration(seconds: 15);

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<Map<String, Object>> _play(
  YlPlayerController player,
  String name,
) async {
  final data = await rootBundle.load('assets/$name');
  final file = File('${Directory.systemTemp.path}/$name');
  await file.writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
  final watch = Stopwatch()..start();

  Future<void> until(bool Function(YlPlayerState) test) async {
    if (!test(player.state)) {
      await player.states.firstWhere(test).timeout(_timeout);
    }
  }

  try {
    final YlPlaybackSession session;
    try {
      session = await player.load(YlFileSource(file.path)).timeout(_timeout);
    } on YlPlayerException catch (error) {
      // Only accept AV1 admission failure during load. A subsequent decoder
      // error during playback, seek or stop must still fail the test.
      if (name != 'mkv-av1-opus.mkv' ||
          error.failure.code != YlFailureCodes.decoderUnavailable) {
        rethrow;
      }
      return {'file': name, 'rejected': error.failure.code};
    }
    await session.ready.timeout(_timeout);
    await player.setVolume(0);
    await session.play().timeout(_timeout);
    await session.firstFrame.timeout(_timeout);
    final firstFrame = watch.elapsedMilliseconds;
    await until((s) => s.timeline.position.inMilliseconds >= 500);
    final state = player.state;
    final engine = name.endsWith('.avi')
        ? YlPlaybackEngine.managedFallback
        : YlPlaybackEngine.media3;
    _check(state.engine == engine, '$name used ${state.engine}');
    _check(
      player.isCurrentFramePresented &&
          state.videoGeometry != null &&
          state.audioTracks.isNotEmpty,
      '$name missing video or audio',
    );
    await session.pause().timeout(_timeout);
    await session.seekTo(const Duration(seconds: 2)).timeout(_timeout);
    await until((s) => (s.timeline.position.inMilliseconds - 2000).abs() < 300);
    final seek = player.state.timeline.position.inMilliseconds;
    await session.play().timeout(_timeout);
    await until((s) => s.timeline.position.inMilliseconds >= 2600);
    _check(
      player.isCurrentFramePresented && player.state.failure == null,
      '$name missing resumed frame',
    );
    return {
      'file': name,
      'engine': state.engine.name,
      'firstFrameMs': firstFrame,
      'seekMs': seek,
      'resumedMs': player.state.timeline.position.inMilliseconds,
    };
  } finally {
    await player.stop().timeout(_timeout);
    await until((s) => s.status == YlPlaybackStatus.idle);
    _check(
      !player.isCurrentFramePresented &&
          player.state.audioTracks.isEmpty &&
          player.state.timeline.position == Duration.zero,
      '$name retained playback state',
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final results = <Map<String, Object>>[];
  try {
    final player = await YlPlayerController.create().timeout(_timeout);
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
        'mkv-avc-aac.mkv',
        'avi-avc-mp3.avi',
        'mkv-av1-opus.mkv',
        'mkv-avc-aac.mkv',
        'mkv-avc-opus.mkv',
      ]) {
        results.add(await _play(player, name));
      }
    } finally {
      await player.dispose().timeout(_timeout);
    }
    debugPrintSynchronously('YL_SPLIT_OK ${jsonEncode(results)}');
  } on Object catch (error) {
    debugPrintSynchronously('YL_SPLIT_ERROR $error');
  }
}
