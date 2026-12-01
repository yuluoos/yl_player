import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/dash_server.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('required hardware tracks AVC, HEVC and reverse seek', (
    tester,
  ) async {
    try {
      final manifest =
          (await rootBundle.loadString(
                'assets/test_media/dash_timeline/cross-codec.mpd',
              ))
              .replaceAll(' width=', ' frameRate="24" width=')
              .replaceAll('codecs="hvc1"', 'codecs="hvc1.1.6.L63.90"');
      final origin = await DashServer.start(
        timelineMarkers: true,
        manifestOverride: manifest,
      );
      addTearDown(origin.close);
      final player = await appleController(tester);
      final session = await player.load(
        YlNetworkSource(origin.automaticUri, networkPolicy: strictNetwork),
        options: const YlLoadOptions(
          decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
        ),
      );
      await readyAndPlay(player, session);
      Future<void> checkPeriod(
        String phase,
        int width,
        int from,
        int until,
      ) async {
        final state = await stateWhere(
          player,
          (s) =>
              s.sessionId == session.id &&
              s.status == YlPlaybackStatus.playing &&
              s.videoGeometry?.encodedSize.width == width &&
              s.timeline.position.inMilliseconds >= from &&
              s.timeline.position.inMilliseconds < until,
        );
        expect(state.failure, isNull);
        expect(state.decoderMode, YlDecoderMode.hardware);
        expect(state.decoderIdentity, isNotNull);
        expect(state.decoderIdentity, isNotEmpty);
        debugPrint(
          'REG_DEC phase=$phase mode=${state.decoderMode.name} '
          'decoder=${state.decoderIdentity} width=$width ms=${state.timeline.position.inMilliseconds}',
        );
      }

      await checkPeriod('initial-avc', 320, 0, 1500);
      await checkPeriod('natural-hevc', 640, 1650, 3000);
      await session.seekTo(const Duration(milliseconds: 300));
      await session.play();
      await checkPeriod('recreated-avc', 320, 480, 1500);
      for (final base in ['/period0/', '/hevc/']) {
        expect(
          origin.childRequests.any(
            (r) => r.path.startsWith(base) && r.path.endsWith('init-0.m4s'),
          ),
          isTrue,
        );
        expect(
          origin.childRequests.any(
            (r) => r.path.startsWith(base) && r.path.contains('chunk-0-'),
          ),
          isTrue,
        );
      }
      await player.stop();
      await stateWhere(
        player,
        (s) => s.sessionId == null && s.status == YlPlaybackStatus.idle,
      );
    } catch (error) {
      debugPrint('REG_DEC failure=$error');
      rethrow;
    }
  });
}
