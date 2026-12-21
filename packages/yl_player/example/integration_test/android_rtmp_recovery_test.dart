import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_frame_observation.dart';
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// Run with tool/rtmp_acceptance/run.py and the Android debug observer.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets(
    'RTMP pauses an outstanding retry and resumes the same recovery budget',
    (tester) async {
      final player = await appleController(tester);
      await player.setVolume(0);
      final start = await rtmp.control('normal');
      final initial = start['accepted'] as int;
      final session = await rtmp.render(player);
      final retries = <YlRetryScheduledEvent>[];
      final subscription = player.events
          .where((e) => e is YlRetryScheduledEvent)
          .cast<YlRetryScheduledEvent>()
          .listen(retries.add);
      addTearDown(subscription.cancel);
      final clock = Stopwatch()..start();

      Future<void> checkpoint(String stage, int attempts, int active) async {
        final peer = await rtmp.peerWhere((s) => s['active'] == active);
        final state = player.state;
        debugPrint(
          'YL_RTMP_RECOVERY=${jsonEncode({'stage': stage, 'elapsedMs': clock.elapsedMilliseconds, 'status': state.status.name, 'retries': retries.length, 'accepted': peer['accepted'] - initial, 'active': peer['active'], 'rebufferMs': state.metrics.rebufferDuration?.inMilliseconds})}',
        );
        expect(state.failure, isNull);
        expect(state.sessionId, session.id);
        expect(retries.length, attempts);
        expect(state.metrics.reconnectCount ?? 0, attempts);
        expect(
          peer['accepted'],
          initial + 1 + attempts - (active == 0 ? 1 : 0),
        );
      }

      Future<void> output(int attempt) async {
        await stateWhere(player, (s) => s.status == YlPlaybackStatus.playing);
        await rtmp.advance(player, milliseconds: 1000);
        final probe = AndroidFrameObservation();
        await probe.installActive(session.id.value);
        try {
          final first = await probe.playbackOutput();
          final audio = await probe.audioRoute();
          await Future<void>.delayed(const Duration(seconds: 2));
          final last = await probe.playbackOutput();
          final end = await probe.audioRoute();
          expectRtmpSurface(player);
          final frames = (last['rendered'] as int) - (first['rendered'] as int);
          final audioFrames = (end!['head'] as int) - (audio!['head'] as int);
          debugPrint(
            'YL_RTMP_PLAYOUT=${jsonEncode({'attempt': attempt, 'frames': frames, 'audioFrames': audioFrames})}',
          );
          expect(frames, greaterThan(0));
          expect(audioFrames, greaterThan(0));
        } finally {
          await probe.remove();
        }
        await checkpoint('playing', attempt, 1);
      }

      Future<YlRetryScheduledEvent> nextRetry() => player.events
          .where((e) => e is YlRetryScheduledEvent && e.sessionId == session.id)
          .cast<YlRetryScheduledEvent>()
          .first
          .timeout(const Duration(seconds: 30));

      await output(0);
      final stall = Stopwatch()..start();
      await rtmp.control('hold');
      try {
        await stateWhere(player, (s) => s.status == YlPlaybackStatus.buffering);
        expect((await rtmp.control('stats'))['heldBytes'], greaterThan(0));
        final first = await nextRetry();
        expect(first.retryIndex, 1);
        expect(stall.elapsedMilliseconds, greaterThanOrEqualTo(14500));
      } finally {
        await rtmp.control('release');
      }
      await output(1);

      final second = nextRetry();
      await rtmp.control('drop');
      expect((await second).retryIndex, 2);
      await session.pause();
      await Future<void>.delayed(const Duration(seconds: 2));
      await checkpoint('paused-backoff', 2, 0);
      expect(player.state.status, YlPlaybackStatus.paused);
      await session.play();
      await stateWhere(
        player,
        (s) => s.status == YlPlaybackStatus.buffering,
        timeout: const Duration(milliseconds: 750),
      );
      await checkpoint('resumed-backoff', 2, 0);
      await output(2);

      final third = nextRetry();
      await rtmp.control('drop');
      expect((await third).retryIndex, 3);
      // This pending attempt already opens at the live edge. Changing mode
      // should neither debit a fourth attempt nor bypass the two-second wait.
      await session.setLivePlaybackMode(YlLivePlaybackMode.lowLatency);
      expect(player.state.livePlayback?.mode, YlLivePlaybackMode.lowLatency);
      await checkpoint('last-retry-low', 3, 0);
      await player.stop();
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(player.state.status, YlPlaybackStatus.idle);
      expect(player.state.sessionId, isNull);
      expect(retries.map((e) => e.delay.inMilliseconds), [500, 1000, 2000]);
      expect(retries.every((e) => e.sessionId == session.id), isTrue);
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], initial + 3);
      expect(after['closed'], start['closed'] + 3);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
