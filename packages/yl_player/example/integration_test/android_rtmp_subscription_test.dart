import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// Opt-in. The host provides a reviewed subset over an owned adb reverse port.
// Keep channel addresses out of the APK, test names and diagnostic messages.
Future<List<Uri>> _channels() async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:28782/playlist'),
    );
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 5));
    final size = response.contentLength;
    if (response.statusCode != 200 || size <= 0 || size > 16384) {
      throw StateError('Expected a small reviewed playlist');
    }
    final lines = const LineSplitter().convert(
      await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 5)),
    );
    final channels = <Uri>[];
    for (final line in lines) {
      if (line.startsWith('#') || line.isEmpty) continue;
      final uri = Uri.tryParse(line);
      if (uri == null ||
          uri.scheme != 'rtmp' ||
          uri.host.isEmpty ||
          uri.hasFragment ||
          uri.hasQuery ||
          uri.userInfo.isNotEmpty) {
        throw StateError('Expected a public RTMP endpoint');
      }
      channels.add(uri);
    }
    if (channels.length < 2 || channels.length > 5) {
      throw StateError('Expected two to five channels');
    }
    return channels;
  } finally {
    client.close(force: true);
  }
}

void main() {
  // The video surface is installed asynchronously after the initial pump.
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'reviewed live channels render and advance after replacement',
    (tester) async {
      final channels = await _channels();
      final player = await appleController(tester);
      final failures = <int>[];
      for (var index = 0; index < channels.length; index++) {
        final watch = Stopwatch()..start();
        final previous = player.state.sessionId;
        final receipt = <String, Object?>{'index': index};
        try {
          final session = await player.load(YlNetworkSource(channels[index]));
          await readyAndPlay(player, session);
          expect(session.id, isNot(previous));
          receipt['firstFrameMs'] = watch.elapsedMilliseconds;
          final start = player.state.timeline.position;
          final current = await stateWhere(
            player,
            (s) =>
                s.sessionId == session.id &&
                (s.failure != null ||
                    s.timeline.position >= start + const Duration(seconds: 10)),
            timeout: const Duration(seconds: 25),
          );
          expect(current.failure, isNull);
          expect(current.timeline.isLive, isTrue);
          expect(current.videoGeometry, isNotNull);
          expectRtmpSurface(player);
          receipt.addAll({
            'width': current.videoGeometry!.encodedSize.width,
            'height': current.videoGeometry!.encodedSize.height,
            'advancedMs': (current.timeline.position - start).inMilliseconds,
            'rebufferCount': current.metrics.rebufferCount,
          });
        } on Object catch (error) {
          failures.add(index);
          receipt['failure'] = error is YlPlayerException
              ? error.failure.code
              : player.state.failure?.code ?? error.runtimeType.toString();
        }
        debugPrint('YL_PUBLIC_RTMP=${jsonEncode(receipt)}');
      }
      await player.stop();
      expect(failures, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  const seconds = int.fromEnvironment('YL_RTMP_PUBLIC_CLOCK_SECONDS');
  if (seconds != 0) {
    testWidgets(
      'first reviewed live channel maintains audio and video playout',
      (tester) async {
        expect(seconds, greaterThanOrEqualTo(360));
        final channels = await _channels();
        final player = await appleController(tester);
        try {
          final session = await player.load(YlNetworkSource(channels.first));
          await readyAndPlay(player, session);
          expect(player.state.timeline.isLive, isTrue);
          expect(player.state.audioTracks, isNotEmpty);
          expect(player.state.videoGeometry, isNotNull);
          await observeRtmpClock(player, session, seconds: seconds);
          expect(player.state.metrics.reconnectCount ?? 0, 0);
        } finally {
          await player.stop();
        }
      },
      timeout: const Timeout(Duration(seconds: seconds + 120)),
    );
  }
}
