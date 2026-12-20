// Opt-in, muted Release probe. Copy a reviewed list to the example's private
// Documents/rtmp.txt after install. Never log locators or native error text.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

const _limit = Duration(seconds: 20);

void _check(bool ok) {
  if (!ok) throw StateError('Unexpected playback state');
}

Future<List<Uri>> _channels() async {
  final file = File('${Directory.systemTemp.parent.path}/Documents/rtmp.txt');
  _check(await file.length() <= 16384);
  final channels = <Uri>[];
  for (final line in await file.readAsLines()) {
    if (line.isEmpty || line.startsWith('#')) continue;
    final uri = Uri.parse(line);
    _check(
      const {'rtmp', 'rtmps'}.contains(uri.scheme) &&
          uri.host.isNotEmpty &&
          uri.pathSegments.length >= 2 &&
          !uri.hasQuery &&
          !uri.hasFragment &&
          uri.userInfo.isEmpty,
    );
    channels.add(uri);
  }
  _check(
    channels.length >= 2 &&
        channels.length <= 5 &&
        channels.toSet().length == channels.length,
  );
  return channels;
}

Future<void> _run(YlPlayerController player, List<Uri> channels) async {
  var passed = 0;
  final ids = <YlPlaybackSessionId>{};
  for (final (index, uri) in channels.indexed) {
    final clock = Stopwatch()..start();
    final row = <String, Object?>{'index': index, 'scheme': uri.scheme};
    var stage = 'load';
    try {
      final session = await player
          .load(YlNetworkSource(uri, intent: YlStreamIntent.live))
          .timeout(_limit);
      _check(ids.add(session.id));
      stage = 'ready';
      await session.ready.timeout(_limit);
      stage = 'firstFrame';
      await session.play().timeout(_limit);
      await session.firstFrame.timeout(_limit);
      row['firstFrameMs'] = clock.elapsedMilliseconds;
      stage = 'progress';
      // First-frame notification can precede the initial stream timestamp.
      // Only count consecutive advances after we have a playing clock.
      final first = await player.states
          .firstWhere(
            (s) =>
                s.sessionId == session.id &&
                (s.failure != null ||
                    (s.status == YlPlaybackStatus.playing &&
                        s.timeline.position > Duration.zero)),
          )
          .timeout(_limit);
      _check(first.failure == null);
      final start = first.timeline.position;
      final elapsed = Stopwatch()..start();
      final samples = <List<int>>[];
      row['elapsedAndProgressMs'] = samples;
      var state = first;
      const minimum = Duration(seconds: 10);
      do {
        await Future<void>.delayed(const Duration(seconds: 1));
        final previous = state.timeline.position;
        state = player.state;
        final step = state.timeline.position - previous;
        samples.add([
          elapsed.elapsedMilliseconds,
          (state.timeline.position - start).inMilliseconds,
        ]);
        _check(
          state.sessionId == session.id &&
              state.failure == null &&
              state.status == YlPlaybackStatus.playing &&
              player.isCurrentFramePresented &&
              step > Duration.zero &&
              step <= const Duration(seconds: 2) &&
              elapsed.elapsed < _limit,
        );
      } while (elapsed.elapsed < minimum ||
          state.timeline.position - start < minimum);
      await WidgetsBinding.instance.endOfFrame.timeout(_limit);
      final size = state.videoGeometry?.encodedSize;
      row.addAll({
        'advancedMs': (state.timeline.position - start).inMilliseconds,
        'width': size?.width,
        'height': size?.height,
        'reconnects': state.metrics.reconnectCount,
        'rebuffers': state.metrics.rebufferCount,
        'decoder': state.decoderMode.name,
        'audioTracks': state.audioTracks.length,
        'frame': player.isCurrentFramePresented,
      });
      _check(
        state.failure == null &&
            state.timeline.isLive &&
            size != null &&
            player.isCurrentFramePresented &&
            player.state.sessionId == session.id &&
            state.status == YlPlaybackStatus.playing,
      );
      passed++;
      stage = 'passed';
    } on Object catch (error) {
      row['error'] = error is YlPlayerException
          ? error.failure.code
          : player.state.failure?.code ??
                (error is TimeoutException ? 'timeout' : 'unexpected');
    }
    row['stage'] = stage;
    stdout.writeln('YL_CHANNEL ${jsonEncode(row)}');
    await stdout.flush();
  }
  await player.stop().timeout(_limit);
  if (player.state.status != YlPlaybackStatus.idle) {
    await player.states
        .firstWhere((s) => s.status == YlPlaybackStatus.idle)
        .timeout(_limit);
  }
  _check(player.state.sessionId == null && passed == channels.length);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  var stage = 'playlist';
  try {
    final channels = await _channels();
    stage = 'create';
    final player = await YlPlayerController.create(
      options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
    );
    try {
      await player.setVolume(0);
      runApp(
        Directionality(
          textDirection: TextDirection.ltr,
          child: YlPlayerView(controller: player),
        ),
      );
      await WidgetsBinding.instance.endOfFrame.timeout(_limit);
      stage = 'playback';
      await _run(player, channels);
      stage = 'dispose';
    } finally {
      await player.dispose().timeout(_limit);
    }
    stdout.writeln('YL_SUBSCRIPTION passed');
  } on Object {
    stdout.writeln('YL_SUBSCRIPTION failed $stage');
  } finally {
    await stdout.flush();
  }
}
