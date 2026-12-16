import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_frame_observation.dart';
import 'support/apple_strict_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // The old CPH2065 clock first jumped about 320 seconds into playback.
  const seconds = int.fromEnvironment(
    'YL_RTMP_CLOCK_SECONDS',
    defaultValue: 360,
  );
  testWidgets(
    'Android RTMP keeps one live connection and a continuous media clock',
    (tester) async {
      expect(seconds, greaterThanOrEqualTo(360));
      final player = await appleController(tester);
      await rtmp.control('normal');
      final before = await rtmp.peerWhere((s) => s['active'] == 0);
      final session = await rtmp.render(player);
      final probe = AndroidFrameObservation();
      await probe.installActive(session.id.value);
      try {
        final start = await probe.playbackOutput();
        var previous = start;
        var checkpoint = start;
        var maxStepError = 0;
        var maxDrift = 0;
        var minBuffer = start['bufferedMs'] as int;
        var maxBuffer = minBuffer;
        var samples = 0;
        while (true) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          final sample = await probe.playbackOutput();
          final state = player.state;
          expect(state.failure, isNull);
          expect(state.sessionId, session.id);
          int delta(String key, Map<String, dynamic> base) =>
              (sample[key] as int) - (base[key] as int);
          final elapsed = delta('clockMs', start);
          final step = delta('clockMs', previous);
          final drift = delta('positionMs', start) - elapsed;
          maxStepError = max(
            maxStepError,
            (delta('positionMs', previous) - step).abs(),
          );
          maxDrift = max(maxDrift, drift.abs());
          minBuffer = min(minBuffer, sample['bufferedMs'] as int);
          maxBuffer = max(maxBuffer, sample['bufferedMs'] as int);
          samples++;
          final done = elapsed >= seconds * 1000;
          final check = delta('clockMs', checkpoint) >= 5000;
          if (check ||
              done ||
              state.metrics.rebufferCount != 0 ||
              maxStepError > 250 ||
              maxDrift >= 1000) {
            final metrics = {
              ...sample,
              'elapsedMs': elapsed,
              'samples': samples,
              'maxStepErrorMs': maxStepError,
              'maxDriftMs': maxDrift,
              'minBufferMs': minBuffer,
              'maxBufferMs': maxBuffer,
              'rebuffers': state.metrics.rebufferCount,
            };
            debugPrint('YL_RTMP_CLOCK=${jsonEncode(metrics)}');
          }
          expect(step, inInclusiveRange(1, 1500));
          expect(maxStepError, lessThanOrEqualTo(250));
          expect(maxDrift, lessThan(1000));
          expect(state.metrics.rebufferCount, 0);
          if (check) {
            expect(delta('rendered', checkpoint), greaterThan(0));
            expect(delta('positionMs', checkpoint), greaterThan(4000));
            checkpoint = sample;
          }
          if (done) break;
          previous = sample;
        }
      } finally {
        await probe.remove();
        await player.stop();
      }
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], before['accepted'] + 1);
      expect(after['closed'], before['closed'] + 1);
    },
    timeout: const Timeout(Duration(seconds: seconds + 120)),
  );
}
