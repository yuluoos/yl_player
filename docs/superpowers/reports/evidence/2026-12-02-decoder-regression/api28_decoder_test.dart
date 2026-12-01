import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/range_media_server.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'API 28 rejects required hardware and retains the active AVC session',
    (tester) async {
      final origin = await RangeMediaServer.start(
        asset: 'assets/test_media/network_seek_h264_aac.mkv',
      );
      addTearDown(origin.close);
      final player = await appleController(tester);
      // The adapter advertises multiple engines. Verify the committed Media3 session below.
      final source = YlNetworkSource(
        origin.mediaUri,
        format: YlMediaFormat.matroska,
      );
      final session = await player.load(source);
      await readyAndPlay(player, session);
      expect(player.state.engine, YlPlaybackEngine.media3);
      expect(player.state.decoderMode, YlDecoderMode.unknown);
      final ids = <YlPlaybackSessionId>{};
      final sub = player.states.listen((s) {
        if (s.sessionId != null) ids.add(s.sessionId!);
      });
      addTearDown(sub.cancel);
      await expectLater(
        player.load(
          source,
          options: const YlLoadOptions(
            decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
          ),
        ),
        failureCode(YlFailureCodes.decoderUnavailable),
      );
      expect(player.state.sessionId, session.id);
      await session.seekTo(const Duration(seconds: 8));
      await session.play();
      final after = await stateWhere(
        player,
        (s) =>
            s.sessionId == session.id &&
            s.status == YlPlaybackStatus.playing &&
            s.timeline.position.inMilliseconds > 8500,
      );
      expect(after.decoderMode, YlDecoderMode.unknown);
      expect(after.failure, isNull);
      expect(ids, {session.id});
      debugPrint(
        'REG_DEC api28 rejected=decoder.unavailable '
        'retainedMode=${after.decoderMode.name} ms=${after.timeline.position.inMilliseconds}',
      );
      await player.stop();
    },
  );
}
