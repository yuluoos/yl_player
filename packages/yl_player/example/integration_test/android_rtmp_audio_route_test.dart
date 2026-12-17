import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_frame_observation.dart';
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'live RTMP returns to A2DP after using the phone speaker',
    (tester) async {
      final player = await appleController(tester);
      final before = await rtmp.control('normal');
      expect(before['active'], 0);
      final session = await rtmp.render(player);
      final probe = AndroidFrameObservation();
      await probe.installActive(session.id.value);
      final clock = Stopwatch()..start();
      var previous = await probe.playbackOutput();
      var maxForwardJump = 0;
      final initialDrops = previous['dropped'] as int;

      Future<void> phase(String route, int seconds) async {
        final begin = clock.elapsedMilliseconds;
        Map<String, dynamic>? first;
        var lastPrint = -1000;
        while (true) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          final out = await probe.playbackOutput();
          final audio = await probe.audioRoute();
          final state = player.state;
          expect(state.failure, isNull);
          expect(state.sessionId, session.id);
          final ms = clock.elapsedMilliseconds;
          int delta(String key) => (out[key] as int) - (previous[key] as int);
          maxForwardJump = max(
            maxForwardJump,
            delta('positionMs') - delta('clockMs'),
          );
          previous = out;
          final sample = {
            'maxForwardJumpMs': maxForwardJump,
            'ms': ms,
            'want': route,
            ...?audio,
            'position': out['positionMs'],
            'buffer': out['bufferedMs'],
            'rendered': out['rendered'],
            'dropped': out['dropped'],
            'rebuffers': state.metrics.rebufferCount,
            'reconnects': state.metrics.reconnectCount,
          };
          final elapsed = first == null ? 0 : ms - (first['ms'] as int);
          final finished = elapsed >= seconds * 1000;
          if (ms - lastPrint >= 1000 ||
              first == null ||
              ms - begin < 2000 ||
              finished) {
            debugPrint('YL_ROUTE=${jsonEncode(sample)}');
            lastPrint = ms;
          }
          if (audio?['route'] != route) {
            expect(first, isNull, reason: 'audio route lost');
            expect(ms - begin, lessThan(8000), reason: 'no output on $route');
            continue;
          }
          first ??= sample;
          expect(sample['underruns'], 0);
          if (!finished) continue;
          expectRtmpSurface(player);
          expect(sample['head'] as int, greaterThan(first['head'] as int));
          expect(
            sample['rendered'] as int,
            greaterThan(first['rendered'] as int),
          );
          expect(
            (sample['position'] as int) - (first['position'] as int),
            greaterThan(elapsed - 1000),
          );
          expect(state.metrics.rebufferCount, 0);
          expect(state.metrics.reconnectCount ?? 0, 0);
          return;
        }
      }

      try {
        await phase('a2dp', 8);
        try {
          await probe.preferSpeaker(true);
          await phase('speaker', 40);
        } finally {
          await probe.preferSpeaker(false);
        }
        await phase('a2dp', 15);
        expect(maxForwardJump, lessThanOrEqualTo(250));
        expect(previous['dropped'], initialDrops);
      } finally {
        await probe.remove();
        await player.stop();
      }
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], before['accepted'] + 1);
      expect(after['closed'], before['closed'] + 1);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
