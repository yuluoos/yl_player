import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

void main() {
  // The video surface is installed asynchronously after the initial pump.
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  // The old CPH2065 clock first jumped about 320 seconds into playback.
  const seconds = int.fromEnvironment(
    'YL_RTMP_CLOCK_SECONDS',
    defaultValue: 360,
  );
  const route = String.fromEnvironment('YL_RTMP_CLOCK_ROUTE');
  testWidgets(
    'Android RTMP keeps one live connection and a continuous media clock',
    (tester) async {
      expect(seconds, greaterThanOrEqualTo(360));
      expect(route, isIn(['', 'speaker', 'a2dp']));
      final player = await appleController(tester);
      await player.setVolume(0);
      await rtmp.control('normal');
      final before = await rtmp.peerWhere((s) => s['active'] == 0);
      final session = await rtmp.render(player);
      try {
        await observeRtmpClock(
          player,
          session,
          seconds: seconds,
          expectedRoute: route.isEmpty ? null : route,
        );
      } finally {
        await player.stop();
      }
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], before['accepted'] + 1);
      expect(after['closed'], before['closed'] + 1);
    },
    timeout: const Timeout(Duration(seconds: seconds + 120)),
  );
}
