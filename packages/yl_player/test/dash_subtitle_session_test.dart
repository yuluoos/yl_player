import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/yl_player.dart';
import 'support/fake_player_platform.dart';

void main() {
  test(
    'public selection renders DASH cues; subsequent subtitle error preserves video',
    () async {
      final dir = await Directory.systemTemp.createTemp('yl-dash-subtitle-');
      addTearDown(() => dir.delete(recursive: true));
      final root = await File('${dir.path}/root.mpd').writeAsString(
        '''<MPD mediaPresentationDuration="PT6S"><Period duration="PT6S"><AdaptationSet mimeType="text/vtt"><Representation id="en"><SegmentTemplate duration="2" media="s-\$Number\$.vtt"/></Representation></AdaptationSet></Period></MPD>''',
      );
      for (final n in [1, 2]) {
        await File('${dir.path}/s-$n.vtt').writeAsString(
          'WEBVTT\n\n00:00:0${(n - 1) * 2}.000 --> 00:00:0${n * 2}.000\nowned $n\n',
        );
      }
      await File('${dir.path}/s-3.vtt').writeAsString('damaged');
      final backend = FakePlatformPlayer();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('dash-subtitle');
      final pending = player.load(YlFileSource(root.path));
      backend.commit(id);
      final session = await pending;
      await session.discoverEmbeddedSubtitles();
      await session.selectSubtitleTrack(
        player.state.subtitles.tracks.single.id,
      );
      void position(int seconds) => backend.emitState(
        backend.state.copyWith(
          revision: backend.state.revision + 1,
          status: YlPlaybackStatus.playing,
          timeline: YlTimeline(position: Duration(seconds: seconds)),
        ),
      );
      position(1);
      backend.emitFirstFrame(id);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'owned 1');
      final event = player.events
          .where((e) => e is YlPlaybackFailedEvent)
          .cast<YlPlaybackFailedEvent>()
          .first;
      position(3);
      final failed = await event.timeout(const Duration(seconds: 3));
      expect(failed.failure.scope, YlFailureScope.command);
      expect(failed.failure.code, YlFailureCodes.subtitleMalformed);
      expect(player.state.status, YlPlaybackStatus.playing);
      expect(player.state.failure, isNull);
      expect(player.state.timeline.position, const Duration(seconds: 3));
      expect(player.isCurrentFramePresented, isTrue);
      // The third segment failed during prefetch. The second remains valid.
      expect(player.textSubtitleCues.single.text.toPlainText(), 'owned 2');
      position(4);
      expect(player.textSubtitleCues, isEmpty);
    },
  );
  for (final interrupt in ['seek', 'failed switch']) {
    test('pending DASH selection stays private during $interrupt', () async {
      final held = Completer<HttpRequest>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) {
        switch (r.uri.path) {
          case '/root.mpd':
            r.response.write(
              '<MPD mediaPresentationDuration="PT6S"><Period duration="PT6S">'
              '${[1, 2, 3].map((i) => '<AdaptationSet id="$i" mimeType="text/vtt"><Representation id="t"><BaseURL>$i.vtt</BaseURL></Representation></AdaptationSet>').join()}'
              '</Period></MPD>',
            );
          case '/1.vtt':
            r.response.write(
              'WEBVTT\n\n00:00:00.000 --> 00:00:06.000\naccepted\n',
            );
          case '/2.vtt':
            held.complete(r);
            return;
          default:
            r.response.write('damaged');
        }
        unawaited(r.response.close());
      });
      final backend = FakePlatformPlayer();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('switch');
      final pending = player.load(
        YlNetworkSource(Uri.parse('http://127.0.0.1:${server.port}/root.mpd')),
      );
      backend.commit(id);
      final session = await pending;
      await session.discoverEmbeddedSubtitles();
      final tracks = player.state.subtitles.tracks;
      await session.selectSubtitleTrack(tracks.first.id);
      void tick(int seconds) => backend.emitState(
        backend.state.copyWith(
          revision: backend.state.revision + 1,
          status: YlPlaybackStatus.paused,
          timeline: YlTimeline(position: Duration(seconds: seconds)),
        ),
      );
      tick(1);
      backend.emitFirstFrame(id);
      final cancelled = expectLater(
        session.selectSubtitleTrack(tracks[1].id),
        throwsA(
          isA<YlPlayerException>().having(
            (e) => e.failure.code,
            'code',
            YlFailureCodes.loadCancelled,
          ),
        ),
      );
      final request = await held.future.timeout(const Duration(seconds: 3));
      tick(2);
      final during = player.state.subtitles.selectedTrackId;
      final visible = player.textSubtitleCues
          .map((e) => e.text.toPlainText())
          .toList();
      if (interrupt == 'seek') {
        await session.seekTo(const Duration(seconds: 3));
        expect(player.textSubtitleCues, isEmpty);
      } else {
        await expectLater(
          session.selectSubtitleTrack(tracks.last.id),
          throwsA(
            isA<YlPlayerException>().having(
              (e) => e.failure.code,
              'code',
              YlFailureCodes.subtitleMalformed,
            ),
          ),
        );
      }
      request.response.write('WEBVTT\n\n00:00:00.000 --> 00:00:06.000\nlate\n');
      await request.response.close().catchError((Object _) {});
      await cancelled;
      tick(3);
      expect(player.state.subtitles.selectedTrackId, tracks.first.id);
      expect(during, tracks.first.id);
      expect(visible, ['accepted']);
      expect(player.state.failure, isNull);
    });
  }
}
