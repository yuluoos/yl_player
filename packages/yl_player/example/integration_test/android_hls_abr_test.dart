import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/abr_network_preflight.dart';
import 'support/apple_strict_support.dart';

// prepare_fixture.py --direct-hls-control served by network_profile.py.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('HLS reports the rendered rendition through bandwidth changes', (
    tester,
  ) async {
    const mode = String.fromEnvironment('YL_ABR_MODE', defaultValue: 'auto');
    const seconds = int.fromEnvironment(
      'YL_ABR_PROGRAMME_SECONDS',
      defaultValue: 40,
    );
    final uri = Uri.parse(const String.fromEnvironment('YL_ABR_URL'));
    expect(mode, isIn(['auto', 'fixed', 'caps']));
    expect(seconds, isIn([40, 120]));
    expect(uri.toString(), 'http://127.0.0.1:${uri.port}/direct-master.m3u8');
    const profile = String.fromEnvironment('YL_ABR_PROFILE');
    final config = {
      'url': uri.toString(),
      'runId': const String.fromEnvironment('YL_ABR_RUN'),
      'profileId': profile,
      'profileHash': const String.fromEnvironment('YL_ABR_PROFILE_SHA256'),
      'mediaHash': const String.fromEnvironment('YL_ABR_MEDIA_SHA256'),
    };
    if (profile.isNotEmpty) await preflightAbr(config);
    final player = await appleController(tester);
    await player.setVolume(0);
    const readTimeoutMs = int.fromEnvironment('YL_ABR_MANAGED_READ_TIMEOUT_MS');
    final networkPolicy = readTimeoutMs == 0
        ? const YlNetworkPolicy.platformDefault()
        : YlNetworkPolicy.managed(
            readTimeout: Duration(milliseconds: readTimeoutMs),
          );
    const autoDetect = bool.fromEnvironment('YL_ABR_AUTO_DETECT');
    final clock = Stopwatch()..start();
    final session = await player.load(
      autoDetect
          ? YlNetworkSource(uri, networkPolicy: networkPolicy)
          : YlNetworkSource(
              uri,
              format: YlMediaFormat.hls,
              intent: YlStreamIntent.onDemand,
              networkPolicy: networkPolicy,
            ),
      options: YlLoadOptions(
        bufferStrategy: const YlBufferStrategy.lowLatency(),
        videoConstraints: mode == 'caps'
            ? const YlVideoConstraints(maxWidth: 320, maxHeight: 180)
            : const YlVideoConstraints(),
      ),
    );
    await session.ready.timeout(const Duration(seconds: 20));
    if (mode == 'fixed') {
      final high = player.state.videoTracks.singleWhere((t) => t.width == 640);
      await session.selectVideoTrack(high.id);
    }
    const fastPlayback = bool.fromEnvironment('YL_ABR_FAST_PLAYBACK');
    if (fastPlayback) {
      await session.setPlaybackSpeed(1.25);
    }
    await readyAndPlay(player, session);
    if (profile.isNotEmpty) {
      final alignment = await alignAbrClock(
        config,
        nowUs: () => clock.elapsedMicroseconds,
      );
      debugPrint('YL_HLS_CLOCK=${jsonEncode(alignment)}');
    }
    final changes = <int>[];
    var visible = 0, mismatches = 0;
    while (clock.elapsed < Duration(seconds: seconds + 55)) {
      final state = player.state;
      expect(state.sessionId, session.id);
      expect(state.failure?.code, isNull, reason: 'HLS playback failure');
      final width = state.videoGeometry?.encodedSize.width.toInt();
      final selected = state.videoTracks.where((t) => t.isSelected).toList();
      if (state.status == YlPlaybackStatus.playing && width != null) {
        visible++;
        if (changes.isEmpty || changes.last != width) changes.add(width);
        if (selected.length != 1 || selected.single.width != width) {
          mismatches++;
        }
      }
      final sample = {
        'elapsedMs': clock.elapsedMilliseconds,
        'positionMs': state.timeline.position.inMilliseconds,
        'bufferedMs': state.timeline.bufferedPosition.inMilliseconds,
        'estimate': state.metrics.estimatedBitrate,
        'rebufferMs': state.metrics.rebufferDuration?.inMilliseconds,
        'status': state.status.name,
        'width': width,
        'selected': selected.map((t) => [t.width, t.bitrate]).toList(),
        'rebuffers': state.metrics.rebufferCount,
      };
      debugPrint('YL_HLS_ABR=${jsonEncode(sample)}');
      if (state.status == YlPlaybackStatus.completed) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    expect(player.state.status, YlPlaybackStatus.completed);
    expect(
      player.state.timeline.position.inMilliseconds,
      greaterThanOrEqualTo(seconds * 1000 - 500),
    );
    expect(visible, greaterThan(seconds));
    expect(
      mismatches,
      0,
      reason: 'One current track must match the visible video',
    );
    if (mode == 'auto') {
      expect(changes, containsAllInOrder([640, 320, 640]));
      if (seconds == 40 &&
          (profile == 'down-and-recover-v1' ||
              profile == 'hls-short-buffer-v1' ||
              (profile == 'weak-repeat-disconnect-v1' &&
                  (readTimeoutMs == 0 ||
                      (fastPlayback && readTimeoutMs == 15000))))) {
        expect(player.state.metrics.rebufferCount, 0);
        expect(player.state.metrics.rebufferDuration, Duration.zero);
      }
    } else {
      expect(changes, [mode == 'fixed' ? 640 : 320]);
    }
    await player.stop();
    expect(player.state.sessionId, isNull);
  }, timeout: const Timeout(Duration(minutes: 4)));
}
