import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_focus_peer.dart';
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// Run with the controlled RTMP publisher and YlAudioFocusPeerInstrumentedTest.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'RTMP keeps the live session across system focus changes',
    (tester) async {
      final player = await appleController(
        tester,
        audioPolicy: YlAudioPolicy.pluginManagedMediaPlayback,
      );
      final before = await rtmp.control('normal');
      expect(before['active'], 0);
      final session = await rtmp.render(player);
      var opened = 1;

      Future<void> checkPeer(int active) async {
        final peer = await rtmp.peerWhere((s) => s['active'] == active);
        expect(peer['accepted'], before['accepted'] + opened);
        expect(peer['closed'], before['closed'] + opened - active);
      }

      Future<void> playing() async {
        final state = await stateWhere(
          player,
          (s) => s.status == YlPlaybackStatus.playing || s.failure != null,
        );
        expect(state.failure, isNull);
        expect(state.sessionId, session.id);
        await observeRtmpClock(
          player,
          session,
          seconds: 6,
          expectedRoute: 'a2dp',
        );
        await checkPeer(1);
      }

      try {
        await playing();
        for (final scenario in [
          'transient',
          'long-transient',
          'duck',
          'gain',
          'user-pause',
        ]) {
          final long = scenario == 'long-transient';
          final manual = scenario == 'gain' || scenario == 'user-pause';
          final request = scenario == 'duck' || scenario == 'gain'
              ? scenario
              : 'transient';
          // Keep the player and its session alive, but give each interruption
          // its own peer so no idle control socket spans playback windows.
          final command = await connectFocusPeer();
          debugPrint('YL_RTMP_INTERRUPT=$scenario');
          await command(request, 'granted');
          late Duration held;
          void expectPaused() {
            final state = player.state;
            expect(state.sessionId, session.id);
            expect(state.failure, isNull);
            expect(state.status, YlPlaybackStatus.paused);
            expect(
              (state.timeline.position - held).inMilliseconds.abs(),
              lessThan(100),
            );
          }

          try {
            final paused = await stateWhere(
              player,
              (s) => s.status == YlPlaybackStatus.paused,
            );
            held = paused.timeline.position;
            if (scenario == 'user-pause') await session.pause();
            // The native focus grace period is three seconds. Only exceeding
            // it releases the transport and requires a fresh live connection.
            await Future<void>.delayed(
              Duration(milliseconds: long ? 4100 : 800),
            );
            expectPaused();
            await checkPeer(long ? 0 : 1);
          } finally {
            await command('release', 'released');
            await command('close', 'closed');
          }
          if (long) opened++;
          if (manual) {
            await Future<void>.delayed(const Duration(milliseconds: 900));
            expectPaused();
            await session.play();
          }
          await playing();
          debugPrint(
            'YL_RTMP_RESUMED case=$scenario manual=$manual opens=$opened',
          );
        }
      } finally {
        await player.stop();
      }
      await checkPeer(0);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
