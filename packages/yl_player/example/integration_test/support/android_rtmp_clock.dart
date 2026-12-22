import 'dart:convert';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/yl_player.dart';

import 'android_frame_observation.dart';

// Native frame counters can advance while Flutter still shows the placeholder.
void expectRtmpSurface(YlPlayerController player) {
  expect(player.isCurrentFramePresented, isTrue);
  final surface = player.nativeVideoSurface;
  final texture = player.textureId.value;
  expect(texture, isNotNull);
  final view = find.descendant(
    of: find.byType(YlPlayerView),
    matching: find.byWidgetPredicate(
      (widget) => surface == null
          ? widget is Texture && widget.textureId == texture
          : widget is PlatformViewLink && widget.viewType == surface.viewType,
      description: 'active Android video surface',
    ),
  );
  expect(view, findsOneWidget);
  expect(view.evaluate().single.size?.isEmpty, isFalse);
}

Future<Map<String, dynamic>> _waitForPlayout(
  AndroidFrameObservation probe,
  Map<String, dynamic> first,
) async {
  var previous = first;
  while (true) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final current = await probe.playbackOutput();
    int delta(String key, Map<String, dynamic> base) =>
        (current[key] as int) - (base[key] as int);
    final elapsed = delta('clockMs', first);
    final advance = delta('positionMs', first);
    final jump = delta('positionMs', previous) - delta('clockMs', previous);
    if (jump > 250) {
      debugPrint(
        'YL_RTMP_START_JUMP=${jsonEncode({'previous': previous, 'current': current, 'jumpMs': jump})}',
      );
    }
    expect(elapsed, lessThanOrEqualTo(1500), reason: 'RTMP playout startup');
    expect(jump, lessThanOrEqualTo(250));
    expect((advance - elapsed).abs(), lessThan(1000));
    if (advance >= 100 && delta('rendered', first) > 0) return current;
    previous = current;
  }
}

Future<void> observeRtmpClock(
  YlPlayerController player,
  YlPlaybackSession session, {
  required int seconds,
  String? expectedRoute,
}) async {
  final probe = AndroidFrameObservation();
  await probe.installActive(session.id.value);
  try {
    // First frame can precede audio playout on Bluetooth. Check the
    // startup interval separately, then measure a full run after both
    // the position and video have advanced. Never ignore forward jumps.
    final first = await probe.playbackOutput();
    final start = await _waitForPlayout(probe, first);
    final startupMs = (start['clockMs'] as int) - (first['clockMs'] as int);
    debugPrint(
      'YL_RTMP_START=${jsonEncode({'startupMs': startupMs, 'advancedMs': (start['positionMs'] as int) - (first['positionMs'] as int), 'rendered': (start['rendered'] as int) - (first['rendered'] as int)})}',
    );
    var previous = start;
    var checkpoint = start;
    var maxStepError = 0;
    var maxDrift = 0;
    var minBuffer = start['bufferedMs'] as int;
    var maxBuffer = minBuffer;
    var samples = 0;
    int? previousHead;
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
      if (expectedRoute != null && (samples == 1 || check || done)) {
        final audio = await probe.audioRoute();
        debugPrint('YL_RTMP_OUTPUT=${jsonEncode(audio)}');
        expect(audio?['route'], expectedRoute);
        expect(audio?['a2dpAvailable'], expectedRoute == 'a2dp');
        expect(audio?['underruns'], 0);
        final head = audio!['head'] as int;
        if (previousHead != null) expect(head, greaterThan(previousHead));
        previousHead = head;
      }
      if (samples == 1 ||
          check ||
          done ||
          state.metrics.rebufferCount != 0 ||
          maxStepError > 250 ||
          maxDrift >= 1000) {
        final metrics = {
          ...sample,
          if (maxStepError > 250) ...{
            'stepMs': step,
            'progressMs': delta('positionMs', previous),
            'previousRendered': previous['rendered'],
            'previousPositionMs': previous['positionMs'],
          },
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
      // Keep the failing checkpoint alongside the audio observation.
      if (expectedRoute != null && (samples == 1 || check || done)) {
        expect(sample['dropped'], 0);
      }
      expect(step, inInclusiveRange(1, 1500));
      expect(maxStepError, lessThanOrEqualTo(250));
      expect(maxDrift, lessThan(1000));
      expect(state.metrics.rebufferCount, 0);
      if (check) {
        expectRtmpSurface(player);
        expect(delta('rendered', checkpoint), greaterThan(0));
        expect(delta('positionMs', checkpoint), greaterThan(4000));
        checkpoint = sample;
      }
      if (done) break;
      previous = sample;
    }
  } finally {
    await probe.remove();
  }
}
