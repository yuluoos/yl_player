import 'dart:async';
import 'dart:io';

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
