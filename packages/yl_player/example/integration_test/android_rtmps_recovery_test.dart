import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart' as rtmp;
import 'support/android_frame_observation.dart';
import 'support/android_rtmp_clock.dart';
import 'support/apple_strict_support.dart';

// Run separately with secure.py and the disposable debug trust anchor.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('RTMPS bounds and cancels a silent TLS handshake', (
    tester,
  ) async {
    final player = await appleController(tester);
    await player.setVolume(0);
    // Use the raw proxy in silent mode to stall before TLS authentication.
    final source = YlNetworkSource(
      Uri.parse('rtmps://127.0.0.1:19351/live/private-marker'),
    );
    try {
      for (final cancel in [true, false]) {
        final before = await rtmp.control('silent');
        final wall = Stopwatch()..start();
        final pending = expectLater(
          player.load(source),
          throwsA(
            isA<YlPlayerException>()
                .having(
                  (e) => e.failure.code,
                  'code',
                  cancel
                      ? YlFailureCodes.loadCancelled
                      : YlFailureCodes.networkRtmpHandshakeFailed,
                )
                .having((e) => e.failure.retryable, 'retryable', !cancel)
                .having(
                  (e) => e.toString(),
                  'diagnostic',
                  isNot(contains('private-marker')),
                ),
          ),
        );
        await rtmp.peerWhere((s) => s['tlsStarts'] == before['tlsStarts'] + 1);
        if (cancel) {
          wall.reset();
          await player.stop();
        }
        await pending.timeout(const Duration(seconds: 16));
        final after = await rtmp.peerWhere((s) => s['active'] == 0);
        final ms = wall.elapsedMilliseconds;
        debugPrint('YL_RTMPS_SETUP cancel=$cancel elapsedMs=$ms');
        expect(ms, cancel ? lessThan(3000) : inInclusiveRange(9500, 15000));
        expect(after['accepted'], before['accepted'] + 1);
        expect(after['closed'], before['closed'] + 1);
        expect(player.state.sessionId, isNull);
      }
    } finally {
      await rtmp.control('normal');
    }
  });

  testWidgets(
    'RTMPS recovers stalled and dropped streams and fences stop during backoff',
    (tester) async {
      final player = await appleController(tester);
      await player.setVolume(0);
      final initial = await rtmp.control('normal');
      final session = await player.load(
        YlNetworkSource(Uri.parse('rtmps://127.0.0.1:19353/live/owned')),
      );
      await readyAndPlay(player, session);
      final retries = <YlRetryScheduledEvent>[];
      final sub = player.events
          .where((e) => e is YlRetryScheduledEvent)
          .cast<YlRetryScheduledEvent>()
          .listen(retries.add);
      addTearDown(sub.cancel);
      await _output(player, session, 0);

      // A short stall must drain the buffer but retain the same socket.
      final short = Stopwatch()..start();
      await _stall(player, initial['accepted'] as int);
      final releasedMs = short.elapsedMilliseconds;
      await stateWhere(player, (s) => s.status == YlPlaybackStatus.playing);
      debugPrint(
        'YL_RTMPS_SHORT releasedMs=$releasedMs playingMs=${short.elapsedMilliseconds}',
      );
      await _output(player, session, 0);
      expect(retries, isEmpty);
      final retained = await rtmp.control('stats');
      expect(retained['accepted'], initial['accepted'] + 1);
      expect(retained['closed'], initial['closed']);
      expect(retained['active'], 1);

      for (var attempt = 1; attempt <= 3; attempt++) {
        final scheduled = player.events.firstWhere(
          (e) => e is YlRetryScheduledEvent && e.sessionId == session.id,
        );
        final watch = Stopwatch()..start();
        if (attempt == 1) {
          await _stall(
            player,
            initial['accepted'] as int,
            untilRetry: scheduled,
          );
          expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(14500));
        } else {
          await rtmp.control('drop');
          await scheduled.timeout(const Duration(seconds: 12));
        }
        debugPrint(
          'YL_RTMPS_RETRY attempt=$attempt scheduledMs=${watch.elapsedMilliseconds}',
        );
        if (attempt == 3) {
          await player.stop();
          await Future<void>.delayed(const Duration(milliseconds: 2500));
          expect(player.state.status, YlPlaybackStatus.idle);
          break;
        }
        await rtmp.peerWhere(
          (s) =>
              s['accepted'] == initial['accepted'] + attempt + 1 &&
              s['active'] == 1,
        );
        await stateWhere(
          player,
          (s) =>
              s.sessionId == session.id &&
              s.metrics.reconnectCount == attempt &&
              s.status == YlPlaybackStatus.playing,
        );
        debugPrint(
          'YL_RTMPS_RECOVER attempt=$attempt playingMs=${watch.elapsedMilliseconds}',
        );
        await _output(player, session, attempt);
      }
      expect(retries.map((e) => e.retryIndex), [1, 2, 3]);
      expect(retries.map((e) => e.delay.inMilliseconds), [500, 1000, 2000]);
      expect(retries.every((e) => e.sessionId == session.id), isTrue);
      final after = await rtmp.peerWhere((s) => s['active'] == 0);
      expect(after['accepted'], initial['accepted'] + 3);
      expect(after['closed'], initial['closed'] + 3);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

Future<void> _stall(
  YlPlayerController player,
  int baseline, {
  Future<YlPlayerEvent>? untilRetry,
}) async {
  await rtmp.control('hold');
  try {
    await stateWhere(player, (s) => s.status == YlPlaybackStatus.buffering);
    final held = await rtmp.control('stats');
    expect(held['heldBytes'], greaterThan(0));
    expect(held['accepted'], baseline + 1);
    expect(held['active'], 1);
    if (untilRetry == null) {
      await Future<void>.delayed(const Duration(seconds: 1));
    } else {
      await untilRetry.timeout(const Duration(seconds: 30));
    }
  } finally {
    await rtmp.control('release');
  }
}

Future<void> _output(
  YlPlayerController player,
  YlPlaybackSession session,
  int attempt,
) async {
  await rtmp.advance(player, milliseconds: 1000);
  final probe = AndroidFrameObservation();
  await probe.installActive(session.id.value);
  try {
    final before = await probe.playbackOutput();
    final start = await probe.audioRoute();
    await Future<void>.delayed(const Duration(seconds: 3));
    final after = await probe.playbackOutput();
    final end = await probe.audioRoute();
    expect(player.state.sessionId, session.id);
    expect(player.state.failure, isNull);
    expect(player.state.metrics.reconnectCount ?? 0, attempt);
    expectRtmpSurface(player);
    final frames = (after['rendered'] as int) - (before['rendered'] as int);
    final position =
        (after['positionMs'] as int) - (before['positionMs'] as int);
    expect(start, isNotNull, reason: 'No playing audio track at window start');
    expect(end, isNotNull, reason: 'No playing audio track at window end');
    final audio = (end!['head'] as int) - (start!['head'] as int);
    debugPrint(
      'YL_RTMPS_OUTPUT=${jsonEncode({'attempt': attempt, 'positionMs': position, 'frames': frames, 'audioFrames': audio})}',
    );
    expect(position, greaterThan(2500));
    expect(frames, greaterThan(0));
    expect(audio, greaterThan(0));
  } finally {
    await probe.remove();
  }
}
