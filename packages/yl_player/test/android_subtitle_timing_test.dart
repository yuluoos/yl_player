import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yl_player/src/subtitles/text_subtitle_runtime.dart';
import 'package:yl_player/yl_player.dart';
import 'package:yl_player_platform_interface/yl_player_platform_interface.dart';

import 'support/ass_fixture.dart';
import 'support/fake_player_platform.dart';

Duration ms(int n) => Duration(milliseconds: n);

class _Backend extends FakePlatformPlayer
    implements YlSubtitleTimingPlatformPlayer {
  final hints = <(YlPlaybackSessionId, Duration?, bool)>[];
  @override
  void hintSubtitleTiming(
    YlPlaybackSessionId sessionId,
    Duration? nextBoundary, {
    required bool continuous,
  }) {
    hints.add((sessionId, nextBoundary, continuous));
  }

  void position(int value) => emitState(
    state.copyWith(
      revision: state.revision + 1,
      status: YlPlaybackStatus.playing,
      timeline: YlTimeline(position: ms(value)),
    ),
  );
}

class _HdrBackend extends _Backend
    implements YlPlatformNativeVideoSurfaceProvider {
  @override
  YlNativeVideoSurface? nativeVideoSurface = const YlNativeVideoSurface(
    viewType: 'test',
    platform: TargetPlatform.android,
    subtitlePresentationLead: Duration(milliseconds: 40),
  );

  void publish(int position, YlPlaybackStatus status, {int buffered = 5000}) {
    emitState(
      state.copyWith(
        revision: state.revision + 1,
        status: status,
        videoGeometry: const YlVideoGeometry(
          encodedSize: YlPixelSize(640, 360),
          displaySize: YlPixelSize(640, 360),
        ),
        timeline: YlTimeline(
          position: ms(position),
          bufferedPosition: ms(buffered),
        ),
      ),
    );
  }
}

class _SecureBackend extends _HdrBackend
    implements
        YlProtectedSubtitleTimingPlatformPlayer,
        YlPlatformProtectedVideoSurfaceProvider {
  @override
  Duration protectedSubtitlePresentationLead = ms(60);
  @override
  YlProtectedVideoSurface? protectedVideoSurface =
      const YlProtectedVideoSurface(
        playerId: 1,
        surfaceId: 2,
        generation: 1,
        sessionId: 'secure',
        supportsSubtitleOverlay: true,
        viewType: 'protected',
        platform: TargetPlatform.android,
      );
  @override
  Future<void> attachProtectedView(
    YlProtectedVideoSurface surface,
    int viewId,
  ) async {}
  @override
  Future<void> detachProtectedView(
    YlProtectedVideoSurface surface,
    int viewId,
  ) async {}
}

class _RefreshBackend extends _HdrBackend
    implements YlSubtitleReplacementPlatformPlayer {
  _RefreshBackend() {
    nativeVideoSurface = const YlNativeVideoSurface(
      viewType: 'test',
      platform: TargetPlatform.android,
      subtitlePresentationLead: Duration(milliseconds: 60),
      subtitleReplacementMargin: Duration(milliseconds: 20),
    );
  }
  final swaps = <(YlPlaybackSessionId, Duration, Duration)>[];
  @override
  void hintSubtitleReplacement(
    YlPlaybackSessionId id,
    Duration sample,
    Duration presentation,
  ) {
    swaps.add((id, sample, presentation));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late YlExternalSubtitle track;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('yl-timing-');
    final f = await File('${dir.path}/test.srt').writeAsString(
      '1\n00:00:01,000 --> 00:00:03,000\nfirst\n\n'
      '2\n00:00:01,000 --> 00:00:02,000\nsecond\n\n'
      '3\n00:00:01,500 --> 00:00:01,800\nthird\n',
    );
    track = YlExternalSubtitle(
      id: 's',
      source: YlFileSource(f.path),
      format: YlSubtitleFormat.srt,
    );
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test(
    'cold secure composition advances only the first isolated opening',
    () async {
      final file = await File('${dir.path}/secure.srt').writeAsString(
        '1\n00:00:01,000 --> 00:00:02,000\nfirst\n\n'
        '2\n00:00:02,500 --> 00:00:04,000\nsecond\n',
      );
      final backend = _SecureBackend();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('secure');
      final pending = player.load(const YlFileSource('/pq.mp4'));
      backend.commit(id);
      final session = await pending;
      backend.publish(500, YlPlaybackStatus.playing);
      await session.replaceExternalSubtitles([
        YlExternalSubtitle(
          id: 'pq',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.srt,
        ),
      ]);
      await session.selectSubtitleTrack('pq');
      backend.emitFirstFrame(id);
      void tick(int value, {int buffered = 5000}) =>
          backend.publish(value, YlPlaybackStatus.playing, buffered: buffered);
      tick(860);
      expect(backend.hints.last, (id, ms(873), false));
      tick(873, buffered: 999);
      expect(player.textSubtitleCues, isEmpty);
      tick(873);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'first');
      expect(backend.hints.last, (id, ms(1940), false));
      tick(939);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'first');
      tick(940);
      tick(1939);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'first');
      tick(1940);
      expect(player.textSubtitleCues, isEmpty);
      expect(backend.hints.last, (id, ms(2440), false));
      tick(2390);
      expect(player.textSubtitleCues, isEmpty);
      tick(2440);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'second');
    },
  );

  test(
    'secure overlay uses only its bounded lead on a current buffered frame',
    () async {
      final backend = _SecureBackend();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('secure');
      final pending = player.load(const YlFileSource('/pq.mp4'));
      backend.commit(id);
      final session = await pending;
      backend.publish(800, YlPlaybackStatus.playing);
      await session.replaceExternalSubtitles([track]);
      await session.selectSubtitleTrack('s');
      void tick(int value, {int buffered = 5000}) =>
          backend.publish(value, YlPlaybackStatus.playing, buffered: buffered);
      tick(950);
      expect(player.textSubtitleCues, isEmpty);
      backend.emitFirstFrame(id);
      tick(940, buffered: 999);
      expect(player.textSubtitleCues, isEmpty);
      tick(940);
      expect(player.textSubtitleCues, hasLength(2));
      expect(backend.hints.last, (id, ms(1440), false));
      expect(player.state.timeline.position, ms(940));
      backend.publish(940, YlPlaybackStatus.paused);
      expect(player.textSubtitleCues, isEmpty);
      backend.protectedSubtitlePresentationLead = ms(61);
      tick(970);
      expect(player.textSubtitleCues, isEmpty);
      backend.protectedSubtitlePresentationLead = ms(60);
      tick(2940);
      expect(player.textSubtitleCues, isEmpty);
      backend.protectedVideoSurface = const YlProtectedVideoSurface(
        playerId: 1,
        surfaceId: 3,
        generation: 2,
        sessionId: 'other',
        supportsSubtitleOverlay: true,
        viewType: 'protected',
        platform: TargetPlatform.android,
      );
      tick(1600);
      expect(player.textSubtitleCues, isEmpty);
    },
  );

  test(
    'HDR refresh hint sends separate sampling and presentation times',
    () async {
      final file = await File('${dir.path}/refresh.srt').writeAsString(
        '1\n00:00:01,000 --> 00:00:01,240\nfirst\n\n'
        '2\n00:00:01,240 --> 00:00:01,480\nsecond\n',
      );
      final backend = _RefreshBackend();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('refresh');
      final pending = player.load(const YlFileSource('/pq.mp4'));
      backend.commit(id);
      final session = await pending;
      backend.publish(800, YlPlaybackStatus.playing);
      await session.replaceExternalSubtitles([
        YlExternalSubtitle(
          id: 's',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.srt,
        ),
      ]);
      await session.selectSubtitleTrack('s');
      backend.emitFirstFrame(id);
      backend.publish(940, YlPlaybackStatus.playing);
      expect(backend.swaps, [(id, ms(1160), ms(1240))]);
      backend.publish(950, YlPlaybackStatus.playing);
      expect(backend.swaps, hasLength(1));
      // Buffering cancels the handoff. User offsets shift both deadlines.
      backend.publish(950, YlPlaybackStatus.buffering);
      expect(backend.hints.last, (id, ms(1000), false));
      backend.publish(1090, YlPlaybackStatus.playing);
      await session.setSubtitleOffset(ms(20));
      expect(backend.swaps.last, (id, ms(1180), ms(1260)));
      backend.publish(1180, YlPlaybackStatus.playing);
      expect(player.textSubtitleCues.single.text.toPlainText(), 'second');
      expect(backend.hints.last, (id, ms(1440), false));
      expect(player.state.timeline.position, ms(1180));
    },
  );

  test(
    'HDR adjacent text swaps on the early tick without moving its clear',
    () async {
      final file = await File('${dir.path}/adjacent.srt').writeAsString(
        '1\n00:00:01,000 --> 00:00:01,240\nold\n\n'
        '2\n00:00:01,240 --> 00:00:01,480\nnew\n',
      );
      final backend = _HdrBackend()
        ..nativeVideoSurface = const YlNativeVideoSurface(
          viewType: 'test',
          platform: TargetPlatform.android,
          subtitlePresentationLead: Duration(milliseconds: 60),
          subtitleReplacementMargin: Duration(milliseconds: 10),
        );
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('swap');
      final pending = player.load(const YlFileSource('/pq.mp4'));
      backend.commit(id);
      final session = await pending;
      backend.publish(800, YlPlaybackStatus.playing);
      await session.replaceExternalSubtitles([
        YlExternalSubtitle(
          id: 'a',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.srt,
        ),
      ]);
      await session.selectSubtitleTrack('a');
      backend.emitFirstFrame(id);
      void tick(int p, {int buffered = 5000}) =>
          backend.publish(p, YlPlaybackStatus.playing, buffered: buffered);
      String current() => player.textSubtitleCues.single.text.toPlainText();
      tick(900);
      expect(backend.hints.last, (id, ms(940), false));
      tick(1169);
      expect(current(), 'old');
      expect(backend.hints.last, (id, ms(1170), false));
      tick(1170, buffered: 1239);
      expect(current(), 'old');
      tick(1170);
      expect(current(), 'new');
      expect(player.state.timeline.position, ms(1170));
      expect(backend.hints.last, (id, ms(1420), false));
      tick(1179);
      expect(current(), 'new');
      tick(1419);
      expect(current(), 'new');
      tick(1420);
      expect(player.textSubtitleCues, isEmpty);
    },
  );

  test(
    'replacement margin excludes gaps, short cues and simultaneous text',
    () async {
      final file = await File('${dir.path}/edges.srt').writeAsString(
        '1\n00:00:01,000 --> 00:00:01,100\na\n\n'
        '2\n00:00:01,101 --> 00:00:01,110\nb\n\n'
        '3\n00:00:01,110 --> 00:00:01,300\nc\n\n'
        '4\n00:00:01,300 --> 00:00:01,500\nd\n\n'
        '5\n00:00:01,500 --> 00:00:02,000\ne\n\n'
        '6\n00:00:01,500 --> 00:00:01,800\nf\n',
      );
      final runtime = TextSubtitleRuntime();
      await runtime.replace([
        YlExternalSubtitle(
          id: 'a',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.srt,
        ),
      ]);
      runtime.select('a');
      runtime.offset(ms(100));
      Duration? replacement(int time) =>
          runtime.nextTextReplacement(ms(time + 100), ms(10));
      expect(replacement(1099), isNull);
      expect(replacement(1101), isNull);
      expect(replacement(1299), ms(1400));
      expect(replacement(1499), isNull);
      expect(replacement(1500), isNull);
    },
  );

  test(
    'HDR overlay lead is bounded by presentation, playback and buffer',
    () async {
      final backend = _HdrBackend();
      final player = await YlPlayerController.create(
        platform: FakePlayerPlatform(backend),
        enableTextSubtitles: true,
      );
      addTearDown(player.dispose);
      const id = YlPlaybackSessionId('hdr');
      final pending = player.load(const YlFileSource('/video.mp4'));
      backend.commit(id);
      final session = await pending;
      backend.publish(800, YlPlaybackStatus.playing);
      await session.replaceExternalSubtitles([track]);
      await session.selectSubtitleTrack('s');
      expect(backend.hints.last, (id, ms(1000), false));
      backend.emitFirstFrame(id);
      backend.publish(900, YlPlaybackStatus.playing);
      expect(backend.hints.last, (id, ms(960), false));
      backend.publish(960, YlPlaybackStatus.playing);
      expect(player.state.timeline.position, ms(960));
      expect(player.textSubtitleCues, hasLength(2));
      expect(backend.hints.last, (id, ms(1460), false));
      for (final status in [
        YlPlaybackStatus.paused,
        YlPlaybackStatus.buffering,
      ]) {
        backend.publish(960, status);
        expect(player.textSubtitleCues, isEmpty);
        expect(backend.hints.last, (id, ms(1000), false));
      }
      backend.publish(960, YlPlaybackStatus.playing, buffered: 999);
      expect(player.textSubtitleCues, isEmpty);
      backend.publish(960, YlPlaybackStatus.playing);
      await session.setSubtitleOffset(ms(100));
      expect(player.textSubtitleCues, isEmpty);
      expect(backend.hints.last, (id, ms(1060), false));
      backend.publish(1060, YlPlaybackStatus.playing);
      expect(player.textSubtitleCues, hasLength(2));
      expect(player.state.subtitles.offset, ms(100));
      backend.nativeVideoSurface = null;
      backend.publish(1060, YlPlaybackStatus.playing);
      expect(player.textSubtitleCues, isEmpty);
    },
  );

  test('unselected catalog schedules no position microtasks', () async {
    final runtime = TextSubtitleRuntime();
    await runtime.replace([track]);
    var queued = 0;
    runZoned(
      () {
        for (var i = 0; i < 60; i++) {
          runtime.updatePosition(ms(i * 250));
        }
      },
      zoneSpecification: ZoneSpecification(
        scheduleMicrotask: (self, parent, zone, task) {
          queued++;
          parent.scheduleMicrotask(zone, task);
        },
      ),
    );
    expect(queued, 0);
    runtime.select('s');
    expect(runtime.timingAt(ms(800)).next, ms(1000));
  });

  test(
    'boundaries merge overlapping starts and ends with both offset signs',
    () async {
      final runtime = TextSubtitleRuntime();
      await runtime.replace([track]);
      expect(runtime.timingAt(ms(0)), (next: null, continuous: false));
      runtime.select('s');
      for (final shift in [-300, 0, 300]) {
        runtime.offset(ms(shift));
        for (final pair in {
          0: 1000,
          1000: 1500,
          1500: 1800,
          1800: 2000,
          2000: 3000,
        }.entries) {
          expect(runtime.timingAt(ms(pair.key == 0 ? 0 : pair.key + shift)), (
            next: ms(pair.value + shift),
            continuous: false,
          ));
        }
        expect(runtime.timingAt(ms(3000 + shift)).next, isNull);
      }
      final first = runtime.cuesAt(ms(1350)).first;
      expect(first.samePresentation(runtime.cuesAt(ms(1400)).first), isTrue);
      runtime.suspendWindow();
      expect(first.samePresentation(runtime.cuesAt(ms(1400)).first), isFalse);
      runtime.select(null);
      expect(runtime.timingAt(ms(0)), (next: null, continuous: false));
    },
  );

  test('ASS fades and moves redraw at each active sample', () async {
    for (final text in [r'{\fad(200,200)}Hi', r'{\move(10,20,100,120)}Hi']) {
      final file = await File(
        '${dir.path}/test.ass',
      ).writeAsString(assFixture(text: text));
      final runtime = TextSubtitleRuntime();
      await runtime.replace([
        YlExternalSubtitle(
          id: 'a',
          source: YlFileSource(file.path),
          format: YlSubtitleFormat.ass,
        ),
      ]);
      runtime.select('a');
      expect(runtime.timingAt(ms(500)), (next: ms(1000), continuous: false));
      expect(runtime.timingAt(ms(1050)), (next: null, continuous: true));
      expect(
        runtime
            .cuesAt(ms(1050))
            .single
            .samePresentation(runtime.cuesAt(ms(1100)).single),
        isFalse,
      );
      expect(runtime.timingAt(ms(3000)), (next: null, continuous: false));
    }
  });

  test(
    'deduplicates hints and rearms on seek only with the standard interval',
    () async {
      for (final interval in [250, 100]) {
        final backend = _Backend();
        final player = await YlPlayerController.create(
          platform: FakePlayerPlatform(backend),
          enableTextSubtitles: true,
          options: YlPlayerOptions(positionUpdateInterval: ms(interval)),
        );
        addTearDown(player.dispose);
        const id = YlPlaybackSessionId('time');
        final pending = player.load(const YlFileSource('/video.mp4'));
        backend.commit(id);
        final session = await pending;
        backend.position(0);
        await session.replaceExternalSubtitles([track]);
        await session.selectSubtitleTrack('s');
        backend.position(500);
        backend.position(600);
        await session.seekTo(ms(1600));
        backend.position(1600);
        await session.selectSubtitleTrack(null);
        expect(
          backend.hints,
          interval == 250
              ? [
                  (id, null, false),
                  (id, ms(1000), false),
                  (id, null, true),
                  (id, ms(1800), false),
                  (id, null, false),
                ]
              : isEmpty,
        );
      }
    },
  );
}
