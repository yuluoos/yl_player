import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// A host opens system Bluetooth settings at each marker, changes the
// connection, and brings the same activity back to the foreground.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'live RTMP survives headset disconnect and reconnect in settings',
    (tester) async {
      final player = await appleController(tester);
      final before = await rtmp.control('normal');
      expect(before['active'], 0);
      final session = await rtmp.render(player);

      Future<void> checkPeer(int opened, int active) async {
        final peer = await rtmp.peerWhere((s) => s['active'] == active);
        expect(peer['accepted'], before['accepted'] + opened);
        expect(peer['closed'], before['closed'] + opened - active);
      }

      Future<void> changeConnection(String action, int opened) async {
        debugPrint('YL_RTMP_BLUETOOTH=$action');
        final paused = await stateWhere(
          player,
          (s) => s.status == YlPlaybackStatus.paused,
          timeout: const Duration(seconds: 45),
        );
        expect(paused.sessionId, session.id);
        await checkPeer(opened, 0);
        final resumed = await stateWhere(
          player,
          (s) => s.status == YlPlaybackStatus.playing || s.failure != null,
          timeout: const Duration(seconds: 45),
        );
        expect(resumed.failure, isNull);
        expect(resumed.sessionId, session.id);
        await checkPeer(opened + 1, 1);
      }

      try {
        await observeRtmpClock(
          player,
          session,
          seconds: 8,
          expectedRoute: 'a2dp',
        );
        await changeConnection('disconnect', 1);
        await observeRtmpClock(
          player,
          session,
          seconds: 40,
          expectedRoute: 'speaker',
        );
        await changeConnection('reconnect', 2);
        await observeRtmpClock(
          player,
          session,
          seconds: 15,
          expectedRoute: 'a2dp',
        );
      } finally {
        await player.stop();
      }
      await checkPeer(3, 0);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
