import 'dart:async';

import 'package:integration_test/integration_test.dart';
import 'package:yl_player/yl_player.dart';

import 'support/apple_strict_support.dart';
import 'support/authenticated_hls_server.dart';
import 'support/ci_playback_registration.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerHlsForbiddenTests();
}

void registerHlsForbiddenTests() {
  for (final (kind, path) in [
    ('master playlist', '/master.m3u8'),
    ('playlist', '/media.m3u8'),
    ('key', '/key.bin'),
    ('segment', '/segment0.ts'),
  ]) {
    testWidgets(
      'authenticated HLS $kind 403 reaches the caller after one request',
      (tester) async {
        final origin = await AuthenticatedHlsServer.start(
          sameOrigin: true,
          forbiddenPath: path,
        );
        addTearDown(origin.close);
        final player = await appleController(tester);
        final frames = <YlFirstFrameEvent>[];
        final events = player.events
            .where((event) => event is YlFirstFrameEvent)
            .cast<YlFirstFrameEvent>()
            .listen(frames.add);
        addTearDown(events.cancel);
        final source = YlNetworkSource(
          origin.masterUri.replace(
            queryParameters: {'signature': 'private-query-marker'},
          ),
          format: YlMediaFormat.hls,
          request: YlHttpRequest(
            credentials: const {'Authorization': 'Bearer denied-hls-marker'},
          ),
        );
        late final YlFailure failure;
        try {
          final session = await player
              .load(source)
              .timeout(const Duration(seconds: 45));
          if (kind == 'master playlist') {
            fail('A denied master playlist unexpectedly admitted a session');
          }
          await session.play();
          failure = (await stateWhere(
            player,
            (s) => s.failure != null,
            timeout: const Duration(seconds: 30),
          )).failure!;
        } on YlPlayerException catch (error) {
          failure = error.failure;
        } on TimeoutException {
          fail(
            'Timed out waiting for $kind denial. '
            'Denied requests: ${origin.requestsFor(path).length}, '
            'status: ${player.state.status.name}, first frames: ${frames.length}',
          );
        }
        expect(failure.code, YlFailureCodes.networkHttpForbidden);
        expect(failure.message, contains('HTTP 403'));
        expect(failure.retryable, isFalse);
        expect(failure.diagnosticId, isNotEmpty);
        expect(frames, isEmpty);
        final text = '${failure.message} ${failure.diagnosticId} $failure';
        for (final marker in [
          path,
          source.uri.host,
          'private-query-marker',
          'denied-hls-marker',
        ]) {
          expect(text, isNot(contains(marker)));
        }
        final requests = origin.requestsFor(path);
        expect(requests, hasLength(1));
        expect(
          requests.single.header('authorization'),
          'Bearer denied-hls-marker',
        );
        if (kind == 'playlist') {
          expect(origin.requestsFor('/segment0.ts'), isEmpty);
        }
        if (kind == 'master playlist') {
          expect(player.state.sessionId, isNull);
          expect(origin.requests, hasLength(1));
        }
        if (kind == 'key') {
          expect(origin.requestsFor('/media.m3u8'), isNotEmpty);
        }
        origin.forbiddenPath = null;
        final recovered = await player.load(source);
        await readyAndPlay(player, recovered);
        expect(origin.requestsFor(path).length, greaterThan(1));
      },
    );
  }
}
