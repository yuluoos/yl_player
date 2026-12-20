import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:tvs/utils/video_playback_error.dart';
import 'package:yl_player/yl_player.dart';

void check(bool ok, String name) {
  if (!ok) throw StateError(name);
}

bool hasCue(String value) {
  var found = false;
  void visit(Element node) {
    final widget = node.widget;
    if (widget is RichText && widget.text.toPlainText().trim() == value)
      found = true;
    node.visitChildElements(visit);
  }

  WidgetsBinding.instance.rootElement!.visitChildElements(visit);
  return found;
}

Future<void> exercise() async {
  final dir = await Directory.systemTemp.createTemp('yl-sub-');
  final player = await YlPlayerController.create(enableTextSubtitles: true);
  try {
    await player.setVolume(0);
    runApp(
      Directionality(
        textDirection: TextDirection.ltr,
        child: YlPlayerView(controller: player),
      ),
    );
    await WidgetsBinding.instance.endOfFrame;
    final asset = await rootBundle.load(
      'assets/test_media/network_seek_h264_aac.mkv',
    );
    final file = await File(
      '${dir.path}/sample.mkv',
    ).writeAsBytes(Uint8List.sublistView(asset));
    final video = YlFileSource(file.path, format: YlMediaFormat.matroska);
    final bad = await File(
      '${dir.path}/bad.srt',
    ).writeAsString('invalid subtitle');
    final good = await File(
      '${dir.path}/good.srt',
    ).writeAsString('1\n00:00:00,000 --> 00:00:18,000\nOwned\n\n');
    YlExternalSubtitle track(String id, File f) => YlExternalSubtitle(
      id: id,
      source: YlFileSource(f.path),
      format: YlSubtitleFormat.srt,
    );
    Future<void> until(bool Function() test) async {
      final watch = Stopwatch()..start();
      while (!test()) {
        check(
          watch.elapsed.inSeconds < 10 && player.state.failure == null,
          'progress',
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    final session = await player.load(video);
    await session.play();
    await session.firstFrame;
    await session.replaceExternalSubtitles([track('good', good)]);
    await session.selectSubtitleTrack('good');
    await until(() => hasCue('Owned'));
    try {
      await session.replaceExternalSubtitles([track('bad', bad)]);
      throw StateError('accepted malformed SRT');
    } on YlPlayerException catch (e) {
      check(
        e.failure.code == YlFailureCodes.subtitleMalformed &&
            videoSubtitleFailureMessage(e.failure.code) == '无法识别字幕内容',
        'malformed guidance',
      );
    }
    final before = player.state.timeline.position.inMilliseconds;
    await until(
      () => player.state.timeline.position.inMilliseconds > before + 1000,
    );
    final elapsed = player.state.timeline.position.inMilliseconds - before;
    check(
      player.state.sessionId == session.id &&
          player.state.failure == null &&
          player.state.subtitles.selectedTrackId == 'good' &&
          hasCue('Owned'),
      'good track lost',
    );
    // A late bitmap error is a controlled input to the actual consumer guard.
    YlPlaybackFailedEvent event(YlFailureScope scope) => YlPlaybackFailedEvent(
      sessionId: session.id,
      revision: player.state.revision,
      occurredAt: Duration.zero,
      failure: YlFailure(
        code: YlFailureCodes.subtitleResourceUnavailable,
        category: YlFailureCategory.source,
        scope: scope,
        message: 'owned',
        diagnosticId: 'text-subtitle',
        retryable: false,
      ),
    );
    final late = event(YlFailureScope.command);
    check(
      videoSubtitleEventMessage(late, session.id) == '字幕图形资源不可用，请重新选择字幕',
      'current command',
    );
    check(
      videoSubtitleEventMessage(event(YlFailureScope.session), session.id) ==
          null,
      'scope',
    );
    await session.seekTo(const Duration(seconds: 6));
    await until(
      () =>
          player.state.timeline.position.inMilliseconds > 6500 &&
          hasCue('Owned'),
    );
    final next = await player.load(video);
    await next.play();
    await next.firstFrame;
    check(
      next.id != session.id &&
          player.state.sessionId == next.id &&
          player.state.failure == null,
      'replacement',
    );
    check(
      videoSubtitleEventMessage(late, next.id) == null &&
          player.state.subtitles.selectedTrackId == null,
      'stale event',
    );
    await good.writeAsString('1\n00:00:00,000 --> 00:00:18,000\nFresh\n\n');
    await next.replaceExternalSubtitles([track('fresh', good)]);
    await next.selectSubtitleTrack('fresh');
    await until(() => hasCue('Fresh'));
    check(player.state.subtitles.selectedTrackId == 'fresh', 'new subtitle');
    await player.stop();
    check(videoSubtitleEventMessage(late, null) == null, 'after stop');
    print(
      'YL_SUB_ROW=${jsonEncode({'advancedMs': elapsed, 'malformedIsolated': true, 'retainedCueAfterSeek': true, 'commandGuard': true, 'staleSuppressed': true, 'freshCue': true})}',
    );
  } finally {
    await player.dispose();
    await dir.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    check(kReleaseMode, 'release');
    await exercise().timeout(const Duration(seconds: 60));
    print('YL_SUB_END=passed');
  } catch (e) {
    print('YL_SUB_END=failed ${e is StateError ? e.message : e.runtimeType}');
  }
}
