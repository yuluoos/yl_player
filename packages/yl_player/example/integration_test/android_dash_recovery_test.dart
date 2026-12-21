import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/dash_server.dart';

const _target = '/period1/chunk-0-00002.m4s';
const _etag = '"segment-v1"';

YlNetworkSource _source(DashServer server) =>
    YlNetworkSource(server.automaticUri, networkPolicy: strictNetwork);

Future<YlFailure> _failure(YlPlayerController player, DashServer server) async {
  try {
    final session = await player.load(_source(server));
    await session.play();
    return (await stateWhere(player, (s) => s.failure != null)).failure!;
  } on YlPlayerException catch (error) {
    return error.failure;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final fault in [
    '503',
    'truncated',
    'changed-etag',
    '404',
    'timeout-no-etag',
  ]) {
    testWidgets('Android DASH second Period segment $fault', (tester) async {
      final unsafeTimeout = fault == 'timeout-no-etag';
      var attempts = 0;
      var cut = 0;
      final server = await DashServer.start(
        handleSegment: (request, bytes) async {
          if (request.uri.path != _target) return false;
          attempts++;
          final response = request.response;
          if (fault == '404' || fault == '503') {
            if (attempts > 1 && fault == '503') return false;
            response.statusCode = int.parse(fault);
            await response.close();
            return true;
          }
          if (attempts == 1) {
            // Advertise the full size, then stall or disconnect midway.
            cut = bytes.length ~/ 2;
            final socket = await response.detachSocket(writeHeaders: false);
            final size = bytes.length;
            try {
              socket.write('HTTP/1.1 200 OK\r\nContent-Length: $size\r\n');
              if (!unsafeTimeout) socket.write('ETag: $_etag\r\n');
              socket.write('Connection: close\r\n\r\n');
              socket.add(bytes.sublist(0, cut));
              await socket.flush();
              if (unsafeTimeout) {
                // Keep the socket open past the three-second body deadline.
                await Future<void>.delayed(const Duration(seconds: 4));
              }
            } finally {
              await socket.close();
            }
            return true;
          }
          response.headers.set(
            HttpHeaders.etagHeader,
            fault == 'changed-etag' ? '"segment-v2"' : _etag,
          );
          return false;
        },
      );
      addTearDown(server.close);
      final player = await appleController(tester);
      await player.setVolume(0);
      final retries = <YlRetryScheduledEvent>[];
      final failed = Completer<YlPlaybackFailedEvent>();
      var failureCount = 0;
      final events = player.events.listen((e) {
        if (e is YlRetryScheduledEvent) retries.add(e);
        if (e is YlPlaybackFailedEvent) {
          failureCount++;
          if (!failed.isCompleted) failed.complete(e);
        }
      });
      addTearDown(events.cancel);
      Future<void> playToEnd() async {
        final session = await player.load(_source(server));
        await readyAndPlay(player, session);
        final end = await stateWhere(
          player,
          (s) => s.status == YlPlaybackStatus.completed,
        );
        expect(end.sessionId, session.id);
        expect(end.timeline.position.inMilliseconds, closeTo(8000, 50));
        expect(end.failure, isNull);
      }

      final expectedFailure = switch (fault) {
        '404' => 'network.http_status.404',
        'changed-etag' => YlFailureCodes.networkFailed,
        'timeout-no-etag' => 'network.read_timeout',
        _ => null,
      };
      if (expectedFailure != null) {
        final failure = await _failure(player, server);
        expect(failure.code, expectedFailure);
        expect(failure.message, isNot(contains(_target)));
      } else {
        await playToEnd();
      }
      await server.settle();
      final noRetry = fault == '404' || unsafeTimeout;
      expect(attempts, noRetry ? 1 : 2);
      expect(retries.map((e) => e.retryIndex), noRetry ? <int>[] : [1]);
      if (fault == '503') {
        expect(retries.single.failure.code, 'network.http_status.503');
      }
      if (unsafeTimeout) {
        // State and event streams are delivered independently.
        final event = await failed.future.timeout(const Duration(seconds: 5));
        expect(event.sessionId, player.state.sessionId);
        expect(event.failure, player.state.failure);
        expect(event.failure.category, YlFailureCategory.network);
        expect(event.failure.scope, YlFailureScope.session);
        expect(event.failure.retryable, isTrue);
        expect(event.failure.diagnosticId, isNotEmpty);
        expect(event.toString(), isNot(contains(server.automaticUri.host)));
        expect(event.toString(), isNot(contains('SocketTimeoutException')));
        // A fresh load can retry the source, never splice unvalidated bytes.
        await playToEnd();
        expect(player.state.sessionId, isNot(event.sessionId));
        expect(attempts, 2);
        expect(server.requestsFor(_target).last.header('if-range'), isNull);
        expect(retries, isEmpty);
        expect(failureCount, 1);
      }
      if (cut > 0 && !unsafeTimeout) {
        final resumed = server.requestsFor(_target).last;
        expect(resumed.header('range'), 'bytes=$cut-');
        expect(resumed.header('if-range'), _etag);
      }
    });
  }

  testWidgets(
    'Android DASH invalid MPD followed by seeks across indexed segments',
    (tester) async {
      final bad = await DashServer.start(manifestOverride: '<MPD><Period>');
      addTearDown(bad.close);
      final player = await appleController(tester);
      await player.setVolume(0);
      expect(
        (await _failure(player, bad)).code,
        YlFailureCodes.containerUnsupported,
      );
      expect(bad.childRequests, isEmpty);
      final good = await DashServer.start(segmentBaseVersion: 1);
      addTearDown(good.close);
      final session = await player.load(_source(good));
      await readyAndPlay(player, session);
      await stateWhere(
        player,
        (s) => s.timeline.position.inMilliseconds >= 300,
      );
      expect(player.state.timeline.duration!.inMilliseconds, closeTo(4000, 50));
      await session.pause();
      final random = Random(42);
      for (final start in [2000, 0, 3000, 1000]) {
        final target = start + random.nextInt(500);
        await session.seekTo(Duration(milliseconds: target));
        await stateWhere(
          player,
          (s) =>
              s.status == YlPlaybackStatus.paused &&
              (s.timeline.position.inMilliseconds - target).abs() <= 150,
        );
        await session.play();
        await stateWhere(
          player,
          (s) =>
              s.status == YlPlaybackStatus.playing &&
              s.videoGeometry != null &&
              s.timeline.position.inMilliseconds >= target + 250 &&
              s.timeline.position.inMilliseconds < target + 1000,
        );
        await session.pause();
      }
      expect(player.state.sessionId, session.id);
      expect(player.state.failure, isNull);
      expect(good.childRequests.any((r) => r.header('range') != null), isTrue);
    },
  );
}
