import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'rtmp_playback_test.dart'
    show advance, control, endpoint, peerWhere, render;
import 'support/android_frame_observation.dart';
import 'support/apple_strict_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('handshake failure before session admission', (tester) async {
    final player = await appleController(tester);
    final before = await control('silent');
    final uri = endpoint('private-marker');
    final rejected = expectLater(
      player.load(YlNetworkSource(uri)),
      throwsA(
        isA<YlPlayerException>()
            .having(
              (e) => e.failure.code,
              'code',
              YlFailureCodes.networkRtmpHandshakeFailed,
            )
            .having((e) => e.failure.retryable, 'retryable', isTrue)
            .having((e) => e.failure.diagnosticId, 'diagnostic', isNotEmpty)
            .having(
              (e) => e.toString(),
              'public diagnostic',
              allOf(
                isNot(contains(uri.host)),
                isNot(contains('private-marker')),
              ),
            ),
      ),
    );
    await peerWhere((s) => s['accepted'] == before['accepted'] + 1);
    await control('drop');
    await rejected.timeout(const Duration(seconds: 15));
    final after = await peerWhere((s) => s['active'] == 0);
    expect(after['accepted'], before['accepted'] + 1);
    expect(player.state.sessionId, isNull);
    debugPrint('ERR06_HANDSHAKE=network.rtmp_handshake_failed');
  });
  testWidgets(
    'established stream cuts exhaust recovery and explicit reopen renders',
    (tester) async {
      final player = await appleController(tester);
      await control('normal');
      final session = await render(player);
      final initial = await control('stats');
      final retries = <YlRetryScheduledEvent>[];
      final sub = player.events
          .where((e) => e is YlRetryScheduledEvent)
          .cast<YlRetryScheduledEvent>()
          .listen(retries.add);
      addTearDown(sub.cancel);
      final observer = AndroidFrameObservation();
      await observer.installActive(session.id.value);
      addTearDown(observer.remove);
      bool publicFrame(Map<Object?, Object?> r) =>
          r['kind'] == 'frame' &&
          r['sessionId'] == session.id.value &&
          r['public'] == true &&
          r['matchesCurrentSurface'] == true;
      final positions = <int>[];
      for (var i = 1; i <= 3; i++) {
        final framesBefore = (await observer.read()).where(publicFrame).length;
        await control('drop');
        await peerWhere((s) => s['accepted'] == initial['accepted'] + i);
        await stateWhere(
          player,
          (s) =>
              s.metrics.reconnectCount == i &&
              s.status == YlPlaybackStatus.playing &&
              s.sessionId == session.id,
        );
        final deadline = DateTime.now().add(const Duration(seconds: 12));
        var frames = 0;
        do {
          final records = await observer.read();
          expect(
            records.where(
              (r) => r['kind'] == 'observationError' || r['kind'] == 'overflow',
            ),
            isEmpty,
          );
          frames = records.where(publicFrame).length;
          if (frames > framesBefore) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } while (DateTime.now().isBefore(deadline));
        expect(frames, greaterThan(framesBefore));
        debugPrint(
          'RTMP Android recovered public frames $framesBefore->$frames',
        );
        await advance(player, milliseconds: 1000);
        positions.add(player.state.timeline.position.inMilliseconds);
      }
      await control('drop');
      final failed = await stateWhere(
        player,
        (s) => s.status == YlPlaybackStatus.failed && s.sessionId == session.id,
      );
      final terminal = failed.failure!;
      expect(terminal.code, YlFailureCodes.networkRtmpDisconnected);
      expect(terminal.diagnosticId, isNotEmpty);
      expect(
        terminal.message,
        allOf(isNot(contains(endpoint().host)), isNot(contains('live/owned'))),
      );
      expect(retries.map((e) => e.retryIndex), [1, 2, 3]);
      expect(retries.map((e) => e.delay.inMilliseconds), [500, 1000, 2000]);
      expect(
        retries.every(
          (e) =>
              e.sessionId == session.id &&
              e.failure.retryable &&
              e.failure.diagnosticId.isNotEmpty,
        ),
        isTrue,
      );
      // Android reports generic scheduled retries and a typed terminal error.
      // Match the Android TV receipt, including distinct diagnostic references.
      expect({
        ...retries.map((e) => e.failure.diagnosticId),
        terminal.diagnosticId,
      }, hasLength(4));
      expect(
        retries.map((e) => e.failure.code),
        everyElement('network.failed'),
      );
      await Future<void>.delayed(const Duration(seconds: 13));
      final quiet = await control('stats');
      expect(quiet['accepted'], initial['accepted'] + 3);
      expect(quiet['active'], 0);
      await player.stop();
      final fresh = await render(player);
      expect(fresh.id, isNot(session.id));
      await advance(player, milliseconds: 1000);
      expect((await control('stats'))['accepted'], initial['accepted'] + 4);
      await player.stop();
      await peerWhere((s) => s['active'] == 0);
      debugPrint(
        'ERR06_STREAM=${jsonEncode({'recovered': positions.length, 'positionsMs': positions, 'retryCodes': retries.map((e) => e.failure.code).toList(), 'delaysMs': retries.map((e) => e.delay.inMilliseconds).toList(), 'terminal': terminal.code, 'quietSeconds': 13, 'explicitNewFirstFrame': true})}',
      );
    },
  );
}
