import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';

// Run against live_fixture.py --protocol hls --hls-catch-up over USB reverse.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('HLS catches up when the user returns to normal speed', (
    tester,
  ) async {
    final uri = Uri.parse(const String.fromEnvironment('YL_LIVE_URL'));
    expect(uri.origin, 'http://127.0.0.1:${uri.port}');
    expect(uri.path, '/live.m3u8');
    final player = await appleController(tester);
    await player.setVolume(0);
    const autoDetect = bool.fromEnvironment('YL_ABR_AUTO_DETECT');
    final session = await player.load(
      autoDetect
          ? YlNetworkSource(uri)
          : YlNetworkSource(
              uri,
              format: YlMediaFormat.hls,
              intent: YlStreamIntent.live,
            ),
      options: const YlLoadOptions(
        bufferStrategy: YlBufferStrategy.lowLatency(),
      ),
    );
    await readyAndPlay(player, session);
    final clock = Stopwatch()..start();
    Future<int> sample(String stage) async {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final state = player.state;
      expect(state.failure, isNull);
      expect(state.sessionId, session.id);
      expect(state.livePlayback?.mode, YlLivePlaybackMode.lowLatency);
      final offset = state.timeline.liveOffset?.inMilliseconds;
      expect(offset, isNotNull, reason: 'Use a timestamped live playlist');
      final position = state.timeline.position.inMilliseconds;
      final duration = state.timeline.duration!.inMilliseconds;
      debugPrint(
        'YL_HLS_EDGE $stage ${clock.elapsedMilliseconds} '
        '${state.status.name} $offset $position $duration',
      );
      return offset!;
    }

    // The standard-tier low-latency buffer allows 5 s plus a 3 s margin.
    // Cross that threshold while a manual rate prohibits automatic jumps.
    await session.setPlaybackSpeed(0.5);
    while (await sample('slow') < 10000) {
      expect(clock.elapsed, lessThan(const Duration(seconds: 25)));
    }
    for (var i = 0; i < 8; i++) {
      expect(await sample('hold'), greaterThan(8000));
    }
    await session.setPlaybackSpeed(1);
    final restored = clock.elapsed;
    while (clock.elapsed - restored < const Duration(seconds: 8)) {
      final offset = await sample('normal');
      if (offset < 6000 && player.state.status == YlPlaybackStatus.playing) {
        return;
      }
    }
    fail('No live-edge recovery after returning to normal speed');
  });
}
