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
  const soak = bool.fromEnvironment('YL_RTMP_EXTENDED_SOAK');
  const repeat = bool.fromEnvironment('YL_RTMP_REPEAT_ROUTE');
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('live RTMP returns to A2DP after using the phone speaker', (
    tester,
  ) async {
    final player = await appleController(tester);
    await player.setVolume(0);
    final before = await rtmp.control('normal');
    expect(before['active'], 0);
    final session = await rtmp.render(player);
    final probe = AndroidFrameObservation();
    await probe.installActive(session.id.value);
    final clock = Stopwatch()..start();
    var previous = await probe.playbackOutput();
    var checkpoint = previous;
    Map<String, dynamic>? anchor;
    var maxDrift = 0;
    var stalledMs = 0;
    var maxStalledMs = 0;
    var samples = 0;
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
        samples++;
        int delta(String key) => (out[key] as int) - (previous[key] as int);
        maxForwardJump = max(
          maxForwardJump,
          delta('positionMs') - delta('clockMs'),
        );
        // Include every transition in the same clock comparison. Allow
        // initial Bluetooth playout to start before measuring drift.
        if (anchor == null &&
            delta('positionMs') > 0 &&
            audio?['route'] == route) {
          anchor = out;
        }
        final start = anchor;
        if (start != null) {
          stalledMs = delta('rendered') > 0 ? 0 : stalledMs + delta('clockMs');
          maxStalledMs = max(maxStalledMs, stalledMs);
          final drift =
              (out['positionMs'] as int) -
              (start['positionMs'] as int) -
              ((out['clockMs'] as int) - (start['clockMs'] as int));
          maxDrift = max(maxDrift, drift.abs());
        }
        previous = out;
        final sample = {
          'maxForwardJumpMs': maxForwardJump,
          'maxDriftMs': maxDrift,
          'maxStalledMs': maxStalledMs,
          'samples': samples,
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
            finished ||
            (audio?['underruns'] ?? 0) != 0 ||
            maxStalledMs >= 500 ||
            maxDrift >= 1000 ||
            maxForwardJump > 250) {
          debugPrint('YL_ROUTE=${jsonEncode(sample)}');
          lastPrint = ms;
        }
        expect(maxDrift, lessThan(1000));
        expect(maxStalledMs, lessThan(500));
        expect(maxForwardJump, lessThanOrEqualTo(250));
        expect(state.metrics.rebufferCount, 0);
        expect(state.metrics.reconnectCount ?? 0, 0);
        if ((out['clockMs'] as int) - (checkpoint['clockMs'] as int) >= 5000) {
          expectRtmpSurface(player);
          expect(
            out['rendered'] as int,
            greaterThan(checkpoint['rendered'] as int),
          );
          expect(
            (out['positionMs'] as int) - (checkpoint['positionMs'] as int),
            greaterThan(4000),
          );
          checkpoint = out;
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
        return;
      }
    }

    try {
      // Straddle both historical stalls (~320 s and ~646 s) without
      // resetting the player, the clock anchor or the RTMP connection.
      const intervals = soak ? [310, 275] : [8, if (repeat) 15];
      for (final seconds in intervals) {
        await phase('a2dp', seconds);
        try {
          await probe.preferSpeaker(true);
          await phase('speaker', 40);
        } finally {
          await probe.preferSpeaker(false);
        }
      }
      await phase('a2dp', 15);
      expect(anchor, isNotNull);
      expect(previous['dropped'], initialDrops);
    } finally {
      await probe.remove();
      await player.stop();
    }
    final after = await rtmp.peerWhere((s) => s['active'] == 0);
    expect(after['accepted'], before['accepted'] + 1);
    expect(after['closed'], before['closed'] + 1);
  }, timeout: const Timeout(Duration(minutes: soak ? 14 : 4)));
}
