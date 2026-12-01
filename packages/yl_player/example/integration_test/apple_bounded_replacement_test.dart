import 'dart:async';

import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/ci_playback_registration.dart';
import 'support/live_flv_server.dart';
import 'support/range_media_server.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('bounded MKV keeps its budget across a pending load and seek', (
    tester,
  ) async {
    const asset = 'assets/test_media/long_60fps_h264_aac.mkv';
    const options = YlLoadOptions(bufferStrategy: strictBuffer);
    final original = await RangeMediaServer.start(asset: asset);
    addTearDown(original.close);
    final requested = Completer<void>();
    final release = Completer<void>();
    final replacement = await RangeMediaServer.start(
      asset: asset,
      beforeResponse: (_) {
        if (!requested.isCompleted) requested.complete();
        return release.future;
      },
    );
    addTearDown(replacement.close);
    final player = await appleController(tester);
    YlNetworkSource source(RangeMediaServer server) =>
        YlNetworkSource(server.mediaUri, format: YlMediaFormat.matroska);
    final samples = _recordBudget(player);

    Future<void> checkProgress(
      YlPlaybackSession session,
      Duration after,
    ) async {
      final state = await stateWhere(
        player,
        (state) =>
            state.sessionId == session.id &&
            state.status == YlPlaybackStatus.playing &&
            state.timeline.position > after &&
            (state.metrics.managedBufferedBytes ?? 0) > 0,
      );
      expect(state.engine, YlPlaybackEngine.managedFallback);
      expect(state.decoderMode, YlDecoderMode.hardware);
      expect(state.failure, isNull);
    }

    final active = await player.load(source(original), options: options);
    await readyAndPlay(player, active);
    await checkProgress(active, Duration.zero);
    final pending = player.load(source(replacement), options: options);
    try {
      await Future.any([
        requested.future,
        pending.then((_) => fail('Replacement committed before its response')),
      ]).timeout(const Duration(seconds: 10));
      await checkProgress(
        active,
        player.state.timeline.position + const Duration(milliseconds: 200),
      );
      await active.seekTo(const Duration(seconds: 8));
      await checkProgress(active, const Duration(milliseconds: 8400));
    } finally {
      release.complete();
    }
    final next = await pending.timeout(const Duration(seconds: 15));
    expect(next.id, isNot(active.id));
    await readyAndPlay(player, next);
    await checkProgress(next, const Duration(milliseconds: 400));
    expect(replacement.requests.any((r) => r.statusCode == 206), isTrue);
    _expectWithinBudget(samples);
    await player.stop();
    await stateWhere(
      player,
      (state) =>
          state.status == YlPlaybackStatus.idle && state.sessionId == null,
    );
  });

  testWidgets('bounded HTTP-FLV keeps its budget across a live reconnect', (
    tester,
  ) async {
    final server = await LiveFlvServer.start(
      asset: 'assets/test_media/h264_aac.flv',
      disconnectFirstConnection: true,
      // Each connection serves one clip with strictly increasing timestamps.
      repeat: false,
      chunkDelay: const Duration(milliseconds: 10),
    );
    addTearDown(server.close);
    final player = await appleController(tester);
    final samples = _recordBudget(player);
    final retries = <YlRetryScheduledEvent>[];
    final subscription = player.events.listen((event) {
      if (event is YlRetryScheduledEvent) retries.add(event);
    });
    addTearDown(subscription.cancel);
    final session = await player.load(
      YlNetworkSource(
        server.streamUri,
        intent: YlStreamIntent.live,
        format: YlMediaFormat.flv,
      ),
      options: const YlLoadOptions(bufferStrategy: strictBuffer),
    );
    await readyAndPlay(player, session);
    final resumed = await stateWhere(
      player,
      (s) =>
          s.sessionId == session.id &&
          s.status == YlPlaybackStatus.playing &&
          (s.metrics.reconnectCount ?? 0) >= 1 &&
          (s.metrics.managedBufferedBytes ?? 0) > 0,
    );
    final advanced = await stateWhere(
      player,
      (s) =>
          s.sessionId == session.id &&
          s.timeline.position >
              resumed.timeline.position + const Duration(milliseconds: 300),
    );
    expect(advanced.failure, isNull);
    expect(advanced.engine, YlPlaybackEngine.managedFallback);
    expect(advanced.decoderMode, YlDecoderMode.hardware);
    expect(server.connectionCount, 2);
    expect(retries.map((e) => e.retryIndex), [1]);
    expect(retries.single.failure.category, YlFailureCategory.network);
    _expectWithinBudget(samples);
    await player.stop();
    await stateWhere(
      player,
      (state) =>
          state.status == YlPlaybackStatus.idle && state.sessionId == null,
    );
  });
}

List<YlPlaybackMetrics> _recordBudget(YlPlayerController player) {
  final samples = <YlPlaybackMetrics>[];
  final subscription = player.states.listen((state) {
    if (state.metrics.managedBufferedBytes != null) samples.add(state.metrics);
  });
  addTearDown(subscription.cancel);
  return samples;
}

void _expectWithinBudget(List<YlPlaybackMetrics> samples) {
  expect(samples, isNotEmpty);
  for (final sample in samples) {
    expect(
      sample.managedBufferedBytes,
      inInclusiveRange(0, strictBuffer.maxManagedBytes!),
    );
    expect(
      sample.managedBufferedDuration?.inMilliseconds,
      inInclusiveRange(0, strictBuffer.maxDuration!.inMilliseconds),
    );
  }
}
