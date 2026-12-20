// Standalone, muted Release probe using only packaged media and a loopback MPD.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

import '../integration_test/support/dash_server.dart';

const _timeout = Duration(seconds: 15);
final _view = GlobalKey();

List<String> _visibleLabels() {
  final labels = <String>[];
  void visit(Element element) {
    final widget = element.widget;
    if (widget is RichText) labels.add(widget.text.toPlainText());
    element.visitChildren(visit);
  }

  _view.currentContext!.visitChildElements(visit);
  return labels;
}

Future<void> _run(YlPlayerController player, DashServer server) async {
  final failures = <YlFailure>[];
  final events = player.events.listen((event) {
    if (event is YlPlaybackFailedEvent) failures.add(event.failure);
  });
  try {
    final session = await player.load(
      YlNetworkSource(
        server.automaticUri,
        format: YlMediaFormat.dash,
        networkPolicy: const YlNetworkPolicy.managed(
          connectTimeout: Duration(seconds: 3),
          readTimeout: Duration(seconds: 5),
          maxRetries: 1,
          baseRetryDelay: Duration(milliseconds: 100),
          maxRetryDelay: Duration(milliseconds: 100),
          maxRedirects: 2,
        ),
      ),
    );
    await session.ready.timeout(_timeout);
    await session.discoverEmbeddedSubtitles();
    final id = player.state.subtitles.tracks.single.id;
    await session.selectSubtitleTrack(id);
    await session.play();
    await session.firstFrame.timeout(_timeout);

    Future<void> check(int ms, String? expected) async {
      if (player.state.timeline.position.inMilliseconds < ms) {
        await player.states
            .firstWhere(
              (s) =>
                  s.timeline.position.inMilliseconds >= ms || s.failure != null,
            )
            .timeout(_timeout);
      }
      await WidgetsBinding.instance.endOfFrame.timeout(_timeout);
      final state = player.state;
      final at = state.timeline.position.inMilliseconds;
      final texts = _visibleLabels();
      final ok =
          at >= ms &&
          at < ms + 750 &&
          state.failure == null &&
          state.subtitles.selectedTrackId == id &&
          player.isCurrentFramePresented &&
          listEquals(texts, [?expected]);
      stdout.writeln(
        'YL_DASH_CUE ${jsonEncode({'positionMs': at, 'expected': expected, 'labels': texts, 'frame': player.isCurrentFramePresented, 'matches': ok, 'errors': failures.map((e) => e.code).toList()})}',
      );
      await stdout.flush();
      if (!ok) throw StateError('Unexpected subtitle state');
    }

    await check(500, 'P0 A');
    await server.mediaEntered.timeout(_timeout);
    await check(2500, 'P0 B');
    server.releaseDelayedMedia();
    await check(3500, 'P0 B');
    if (failures.isEmpty) throw StateError('No prefetch failure');
    await check(4500, null);
    await check(5500, null);
    await check(7500, 'P1 B');
    if (failures.any(
      (e) =>
          e.scope != YlFailureScope.command ||
          e.code != YlFailureCodes.subtitleMalformed,
    )) {
      throw StateError('Unexpected failure');
    }
  } finally {
    server.releaseDelayedMedia();
    await events.cancel();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // devicectl --console captures the app's streams in an iOS Release build.
  stdout.writeln('YL_DASH_START');
  await stdout.flush();
  try {
    final original = await rootBundle.loadString(
      'assets/test_media/dash_timeline/gap.mpd',
    );
    final server = await DashServer.start(
      timelineMarkers: true,
      delayedMediaPrefix: '/period1/sub-10.vtt',
      manifestOverride: original.replaceAll(
        '</Period>',
        '<AdaptationSet id="7" contentType="text" mimeType="text/vtt" lang="en">'
            '<Representation id="sub"><SegmentTemplate timescale="1" presentationTimeOffset="10" media="sub-\$Time\$.vtt">'
            '<SegmentTimeline><S t="10" d="2" r="1"/></SegmentTimeline>'
            '</SegmentTemplate></Representation></AdaptationSet></Period>',
      ),
      subtitleFiles: {
        for (final p in [0, 1])
          for (final t in [10, 12])
            '/period$p/sub-$t.vtt': utf8.encode(
              p == 1 && t == 10
                  ? 'damaged'
                  : 'WEBVTT\n\n00:00:$t.000 --> 00:00:${t + 2}.000\nP$p ${t == 10 ? "A" : "B"}\n',
            ),
      },
    );
    try {
      final player = await YlPlayerController.create(
        enableTextSubtitles: true,
        options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
      );
      try {
        await player.setVolume(0);
        runApp(
          Directionality(
            textDirection: TextDirection.ltr,
            child: YlPlayerView(key: _view, controller: player),
          ),
        );
        await WidgetsBinding.instance.endOfFrame;
        await _run(player, server);
      } finally {
        await player.dispose();
      }
    } finally {
      await server.close();
    }
    stdout.writeln('YL_DASH_COMPLETE');
  } on Object catch (error) {
    stdout.writeln('YL_DASH_ERROR ${error.runtimeType}');
  } finally {
    await stdout.flush();
  }
}
