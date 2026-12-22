import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_frame_observation.dart';
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// Disconnect at the headset, without opening settings or hiding the player.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    // The route assertions use AudioTrack state even when the controller is muted.
    'foreground RTMP stays paused when the headset goes away',
    (tester) async {
      final player = await appleController(
        tester,
        audioPolicy: YlAudioPolicy.pluginManagedMediaPlayback,
      );
      await player.setVolume(0);
      final before = await rtmp.control('normal');
      expect(before['active'], 0);
      final session = await rtmp.render(player);
      final probe = AndroidFrameObservation();
      var leftForeground = false;
      final lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          if (state != AppLifecycleState.resumed) leftForeground = true;
        },
      );
      addTearDown(lifecycle.dispose);
      try {
        await observeRtmpClock(
          player,
          session,
          seconds: 6,
          expectedRoute: 'a2dp',
        );
        await probe.installActive(session.id.value);
        try {
          debugPrint('YL_HEADSET=disconnect');
          final paused = await stateWhere(
            player,
            (s) => s.status == YlPlaybackStatus.paused || s.failure != null,
            timeout: const Duration(minutes: 4),
          );
          expect(paused.failure, isNull);
          final timer = Stopwatch()..start();
          Future<void> checkPaused() async {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            expect(leftForeground, isFalse);
            final state = player.state;
            expect(state.sessionId, session.id);
            expect(state.status, YlPlaybackStatus.paused);
            expect(state.failure, isNull);
            expect(
              (state.timeline.position - paused.timeline.position)
                  .inMilliseconds
                  .abs(),
              lessThan(100),
            );
            expect(
              await probe.audioRoute(),
              isNull,
              reason: 'audio playing while paused',
            );
          }

          while (await probe.a2dpAvailable()) {
            expect(timer.elapsed, lessThan(const Duration(seconds: 10)));
            await checkPaused();
          }
          for (var i = 0; i < 12; i++) {
            await checkPaused();
            expect(await probe.a2dpAvailable(), isFalse);
          }
          debugPrint('YL_HEADSET=reconnect');
          while (!await probe.a2dpAvailable()) {
            expect(timer.elapsed, lessThan(const Duration(minutes: 4)));
            await checkPaused();
          }
          for (var i = 0; i < 8; i++) {
            await checkPaused();
            expect(await probe.a2dpAvailable(), isTrue);
          }
          debugPrint(
            'YL_HEADSET=paused heldMs=${timer.elapsedMilliseconds} positionMs=${paused.timeline.position.inMilliseconds}',
          );
        } finally {
          await probe.remove();
        }
        await session.play();
        await stateWhere(player, (s) => s.status == YlPlaybackStatus.playing);
        await observeRtmpClock(
          player,
          session,
          seconds: 10,
          expectedRoute: 'a2dp',
        );
        expect(leftForeground, isFalse);
        expect(binding.lifecycleState, AppLifecycleState.resumed);
        debugPrint('YL_HEADSET=resumed');
      } finally {
        await player.stop();
      }
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], before['accepted'] + 1);
      expect(after['closed'], before['closed'] + 1);
    },
    timeout: const Timeout(Duration(minutes: 9)),
  );
}
