import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/apple_strict_support.dart';

// Host sends HOME and reopens this activity at the respective markers.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('RTMP pauses in background and resumes the same session', (
    tester,
  ) async {
    final player = await appleController(tester);
    await rtmp.control('normal');
    final session = await rtmp.render(player);
    await rtmp.advance(player, milliseconds: 1000);
    debugPrint('YL_RTMP_PHASE=background');
    await stateWhere(player, (s) => s.status == YlPlaybackStatus.paused);
    final held = player.state.timeline.position;
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(player.state.timeline.position, held);
    debugPrint('YL_RTMP_PHASE=foreground');
    await stateWhere(
      player,
      (s) =>
          s.status == YlPlaybackStatus.playing &&
          s.timeline.position > held + const Duration(milliseconds: 500),
    );
    await rtmp.advance(player, milliseconds: 1000);
    expect(player.state.sessionId, session.id);
    expect(player.state.failure, isNull);
    await player.stop();
    await rtmp.peerWhere((s) => s['active'] == 0);
  });
}
