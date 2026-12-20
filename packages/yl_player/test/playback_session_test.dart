import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/src/player_controller.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';
import 'support/fake_player_platform.dart';

const s1 = YlPlaybackSessionId('s1');
const s2 = YlPlaybackSessionId('s2');
final source = YlNetworkSource(Uri.parse('https://example.test/a.mp4'));
const failure = YlPlayerException(
  YlFailure(
    category: YlFailureCategory.decoder,
    code: YlFailureCodes.decoderUnavailable,
    message: 'Unavailable.',
    retryable: false,
    scope: YlFailureScope.session,
    diagnosticId: 'test',
  ),
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakePlatformPlayer backend;
  late YlPlayerController player;
  setUp(() async {
    backend = FakePlatformPlayer();
    player = await YlPlayerController.create(
      platform: FakePlayerPlatform(backend),
    );
  });
  tearDown(() async {
    await player.dispose();
  });
  test(
    'optional video selection rejects unsupported and stale sessions',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final session = await loading;
      await expectLater(session.selectVideoTrack(''), throwsArgumentError);
      await expectLater(
        session.selectVideoTrack(null),
        throwsA(
          isA<YlPlayerException>()
              .having(
                (error) => error.failure.code,
                'code',
                YlFailureCodes.policyUnsupported,
              )
              .having(
                (error) => error.failure.category,
                'category',
                YlFailureCategory.unsupported,
              )
              .having(
                (error) => error.failure.scope,
                'scope',
                YlFailureScope.command,
              ),
        ),
      );
      expect(backend.calls, isEmpty);
      final next = player.load(source);
      backend.commit(s2);
      await next;
      await expectLater(
        session.selectVideoTrack('v0'),
        throwsA(
          isA<YlPlayerException>().having(
            (error) => error.failure.code,
            'code',
            YlFailureCodes.sessionStale,
          ),
        ),
      );
    },
  );
  test('paused app observer cannot delay public dispose completion', () async {
    final observer = player.states.listen((_) {});
    observer.pause();
    try {
      await player.dispose().timeout(const Duration(milliseconds: 100));
      expect(backend.disposeCount, 1);
    } finally {
      await observer.cancel();
      await player.dispose();
    }
  });
  for (final replyBeforeDispose in [true, false]) {
    for (final succeeds in [true, false]) {
      test(
        'dispose settles load when a backend ${succeeds ? 'commit' : 'error'} '
        'is queued ${replyBeforeDispose ? 'before' : 'after'} disposal',
        () async {
          final pending = player.load(source);
          final rejected = expectLater(
            pending.timeout(const Duration(seconds: 1)),
            throwsA(
              isA<YlPlayerException>().having(
                (e) => e.failure.code,
                'code',
                YlFailureCodes.playerDisposed,
              ),
            ),
          );
          void reply() {
            if (succeeds) {
              backend.commit(s1);
            } else {
              backend.loads.single.completeError(failure);
            }
          }

          if (replyBeforeDispose) reply();
          final disposing = player.dispose();
          if (!replyBeforeDispose) reply();
          await Future.wait([disposing, rejected]);
          expect(backend.disposeCount, 1);
          expect(player.isCurrentFramePresented, isFalse);
        },
      );
    }
  }
  for (final close in [false, true]) {
    test(
      'transport ${close ? 'close' : 'error'} settles committed loading milestones without playback failure',
      () async {
        final loading = player.load(source);
        backend.commit(s1);
        final session = await loading;
        final before = player.state;
        final states = <YlPlayerState>[];
        final events = <YlPlayerEvent>[];
        player.states.listen(states.add);
        player.events.listen(events.add);
        final ready = expectLater(
          session.ready.timeout(const Duration(milliseconds: 300)),
          throwsA(isA<YlPlayerException>()),
        );
        final frame = expectLater(
          session.firstFrame.timeout(const Duration(milliseconds: 300)),
          throwsA(isA<YlPlayerException>()),
        );
        if (close) {
          await backend.stateController.close();
        } else {
          backend.eventController.addError(
            StateError('private native details'),
          );
        }
        await Future.wait([ready, frame]);
        await player.dispose();
        expect(player.state, before);
        expect(states, isEmpty);
        expect(events, isEmpty);
        expect(player.textureId.value, isNull);
        expect(backend.disposeCount, 1);
        await expectLater(session.play(), throwsA(isA<YlPlayerException>()));
      },
    );
  }
  test(
    'commit, Ready and First Frame are separate; replacement makes old commands stale',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final first = await loading;
      var ready = false;
      var frame = false;
      first.ready.then((_) => ready = true);
      first.firstFrame.then((_) => frame = true);
      backend.emit(status: YlPlaybackStatus.buffering);
      await Future<void>.delayed(Duration.zero);
      expect(ready, isFalse);
      backend.emit(status: YlPlaybackStatus.ready);
      await first.ready;
      expect(frame, isFalse);
      backend.emitFirstFrame(s1);
      await first.firstFrame;
      await first.play();
      expect(backend.lastCommand, ('play', s1));
      final next = player.load(source);
      backend.commit(s2);
      final second = await next;
      final count = backend.calls.length;
      await expectLater(
        first.pause(),
        throwsA(
          isA<YlPlayerException>().having(
            (e) => e.failure.code,
            'code',
            YlFailureCodes.sessionStale,
          ),
        ),
      );
      expect(backend.calls.length, count);
      expect(second.id, s2);
    },
  );
  test(
    'early milestones and older same-session event revision survive load reply gap',
    () async {
      final loading = player.load(source);
      backend.commit(s1, reply: false);
      backend.emit(status: YlPlaybackStatus.ready);
      final revision = backend.state.revision;
      backend.emit(status: YlPlaybackStatus.paused);
      backend.emitFirstFrame(s1, revision: revision);
      backend.loads.single.complete(const YlPlatformLoadResult(sessionId: s1));
      final session = await loading;
      await session.ready;
      await session.firstFrame;
    },
  );
  test(
    'new Load promptly cancels older unresolved caller; late result cannot replace',
    () async {
      final first = player.load(source);
      final rejection = expectLater(
        first,
        throwsA(
          isA<YlPlayerException>().having(
            (e) => e.failure.code,
            'code',
            YlFailureCodes.loadCancelled,
          ),
        ),
      );
      final next = player.load(source);
      await rejection;
      backend.commit(s2, index: 1);
      final session = await next;
      backend.loads.first.complete(const YlPlatformLoadResult(sessionId: s1));
      await session.play();
      expect(player.state.sessionId, s2);
    },
  );
  test(
    'precommit failure preserves old pending Ready and command authority',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final old = await loading;
      final next = player.load(source);
      backend.loads.last.completeError(failure);
      await expectLater(next, throwsA(same(failure)));
      await old.play();
      backend.emit(status: YlPlaybackStatus.ready);
      await old.ready;
    },
  );
  test(
    'postcommit native failure completes pending milestones once; command failure changes nothing',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final session = await loading;
      final states = <YlPlayerState>[];
      final events = <YlPlayerEvent>[];
      player.states.listen(states.add);
      player.events.listen(events.add);
      backend.commandError = failure;
      await expectLater(session.play(), throwsA(same(failure)));
      expect(states, isEmpty);
      expect(events, isEmpty);
      final readyError = expectLater(
        session.ready,
        throwsA(isA<YlPlayerException>()),
      );
      final frameError = expectLater(
        session.firstFrame,
        throwsA(isA<YlPlayerException>()),
      );
      backend.emit(status: YlPlaybackStatus.failed, failure: failure.failure);
      backend.emitEvent(
        YlPlaybackFailedEvent(
          sessionId: s1,
          revision: backend.state.revision,
          occurredAt: Duration.zero,
          failure: failure.failure,
        ),
      );
      await readyError;
      await frameError;
      expect(states, hasLength(1));
      expect(events, hasLength(1));
    },
  );
  test('stop invalidates milestones and rejects old handle locally', () async {
    Future<YlFailure> rejected(Future<void> operation) async {
      try {
        await operation;
        fail('Expected a stale session');
      } on YlPlayerException catch (error) {
        return error.failure;
      }
    }

    final loading = player.load(source);
    backend.commit(s1);
    final session = await loading;
    await player.stop();
    final ready = await rejected(session.ready);
    final frame = await rejected(session.firstFrame);
    final play = await rejected(session.play());
    expect(ready, frame);
    expect(play.diagnosticId, isNot(ready.diagnosticId));
    for (final failure in [ready, play]) {
      expect(failure.code, YlFailureCodes.sessionStale);
      expect(failure.category, YlFailureCategory.cancelled);
      expect(failure.scope, YlFailureScope.command);
      expect(failure.retryable, isFalse);
      expect(failure.message, contains('current session'));
    }
    expect(player.state.failure, isNull);
  });
  test(
    'successful Stop invalidates commands before delayed idle delivery',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final session = await loading;
      backend.emitIdleOnStop = false;
      await player.stop();
      final count = backend.calls.length;
      await expectLater(
        session.play(),
        throwsA(
          isA<YlPlayerException>().having(
            (e) => e.failure.code,
            'code',
            YlFailureCodes.sessionStale,
          ),
        ),
      );
      expect(backend.calls.length, count);
      expect(player.state.sessionId, s1);
    },
  );
  test(
    'rejected Stop preserves healthy handle and pending milestones',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      final session = await loading;
      backend.stopError = failure;
      await expectLater(player.stop(), throwsA(same(failure)));
      await session.play();
      backend.emit(status: YlPlaybackStatus.ready);
      await session.ready;
      expect(player.state.sessionId, s1);
    },
  );
  test(
    'successful Stop ignores late events before idle and late reply cannot invalidate newer session',
    () async {
      final loading = player.load(source);
      backend.commit(s1);
      await loading;
      backend.emitIdleOnStop = false;
      await player.stop();
      final events = <YlPlayerEvent>[];
      final subscription = player.events.listen(events.add);
      backend.emitFirstFrame(s1);
      expect(events, isEmpty);
      await subscription.cancel();

      final secondLoad = player.load(source);
      backend.commit(s2);
      final second = await secondLoad;
      backend.stopReply = Completer<void>();
      final stopping = player.stop();
      final newerLoad = player.load(source);
      const s3 = YlPlaybackSessionId('s3');
      backend.commit(s3);
      final newer = await newerLoad;
      backend.stopReply!.complete();
      await stopping;
      backend.emit(status: YlPlaybackStatus.ready);
      await newer.ready.timeout(const Duration(seconds: 1));
      await newer.play();
      await expectLater(second.play(), throwsA(isA<YlPlayerException>()));
    },
  );
  test('unused milestone failures produce no uncaught zone errors', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final b = FakePlatformPlayer();
      final p = await YlPlayerController.create(
        platform: FakePlayerPlatform(b),
      );
      final load = p.load(source);
      b.commit(s1);
      await load;
      b.emit(status: YlPlaybackStatus.failed, failure: failure.failure);
      await Future<void>.delayed(Duration.zero);
      await p.dispose();
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
  });
}
