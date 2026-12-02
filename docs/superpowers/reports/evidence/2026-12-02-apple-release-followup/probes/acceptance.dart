import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:yl_player/yl_player.dart';
import 'package:yl_player/src/subtitles/pgs_overlay.dart';
import 'pgs_fixture.dart';
import 'dns_probe.dart' as dns;

void check(bool v, String text) {
  if (!v) throw StateError(text);
}

Future<void> until(bool Function() predicate, String stage) async {
  final clock = Stopwatch()..start();
  while (!predicate()) {
    if (clock.elapsed > const Duration(seconds: 18)) throw StateError(stage);
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
}

Future<Map<String, Object?>> sub() async {
  final folder = await Directory.systemTemp.createTemp('apple-subtitle-check-');
  final player = await YlPlayerController.create(
    enableTextSubtitles: true,
    options: const YlPlayerOptions(
      decoderPolicy: YlDecoderPolicy.systemDefault,
      audioPolicy: YlAudioPolicy.appManaged,
    ),
  );
  final errors = <YlPlaybackFailedEvent>[];
  final events = player.events
      .where((e) => e is YlPlaybackFailedEvent)
      .cast<YlPlaybackFailedEvent>()
      .listen(errors.add);
  final overlay = ValueNotifier<Widget>(const SizedBox.shrink());
  runApp(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        children: [
          Positioned.fill(child: YlPlayerView(controller: player)),
          Positioned.fill(
            child: ValueListenableBuilder<Widget>(
              valueListenable: overlay,
              builder: (_, value, __) => value,
            ),
          ),
        ],
      ),
    ),
  );
  try {
    final file = File('${folder.path}/input.mkv');
    await file.writeAsBytes(
      (await rootBundle.load(
        'assets/test_media/network_seek_h264_aac.mkv',
      )).buffer.asUint8List(),
    );
    final session = await player.load(YlFileSource(file.path));
    await session.ready.timeout(const Duration(seconds: 15));
    await session.play();
    stdout.writeln('APPLE_STAGE playing');
    final f = File('${folder.path}/bitmap.sup');
    await f.writeAsBytes(pgsFixture(clear: false, paletteUpdate: false));
    await session.replaceExternalSubtitles([
      YlExternalSubtitle(
        id: 'bitmap',
        source: YlFileSource(f.path),
        format: YlSubtitleFormat.pgs,
      ),
    ]);
    await session.selectSubtitleTrack('bitmap');
    await until(() => player.textSubtitleCues.isNotEmpty, 'bitmap cue');
    final cue = player.textSubtitleCues.single;
    final start = player.state.timeline.position.inMilliseconds;
    int calls = 0;
    overlay.value = PgsSubtitleOverlay(
      frame: cue.cue.pgs!,
      onFailure: cue.onRenderFailure,
      decoder: (bitmap) async {
        calls++;
        // Exercise the actual engine's decode failure while keeping the media and parsed cue valid.
        final codec = await ui.instantiateImageCodec(
          Uint8List.fromList([0, 1, 2, 3]),
        );
        try {
          return (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      },
    );
    await until(() => errors.isNotEmpty, 'renderer did not report failure');
    final failure = errors.single.failure;
    cue.onRenderFailure!();
    final numAfter = errors.length;
    check(numAfter == 1 && calls == 1, 'duplicate');
    check(
      failure.code == YlFailureCodes.subtitleResourceUnavailable &&
          failure.category == YlFailureCategory.resource &&
          failure.scope == YlFailureScope.command &&
          !failure.retryable,
      'error mapping',
    );
    check(
      failure.diagnosticId.isNotEmpty && !failure.message.contains(folder.path),
      'diagnostic',
    );
    await until(
      () => player.state.timeline.position.inMilliseconds > start + 500,
      'video stopped',
    );
    check(
      player.state.sessionId == session.id &&
          player.state.failure == null &&
          player.state.subtitles.selectedTrackId == 'bitmap',
      'session changed',
    );
    overlay.value = const SizedBox.shrink();
    final good = File('${folder.path}/caption.srt');
    await good.writeAsString(
      '1\n00:00:00,000 --> 00:01:00,000\nRecovery cue\n',
    );
    await session.replaceExternalSubtitles([
      YlExternalSubtitle(
        id: 'text',
        source: YlFileSource(good.path),
        format: YlSubtitleFormat.srt,
      ),
    ]);
    await session.selectSubtitleTrack('text');
    await until(() => player.textSubtitleCues.isNotEmpty, 'replacement cue');
    final rejected = <Map<String, Object?>>[];
    for (final kind in ['malformed', 'overBudget']) {
      final file = File('${folder.path}/private-fixture');
      if (kind == 'malformed') {
        await file.writeAsString('broken private marker');
      } else {
        await file.writeAsBytes([...pgsPcs(width: 8193), ...pgsEnd()]);
      }
      try {
        await session.replaceExternalSubtitles([
          YlExternalSubtitle(
            id: 'invalid',
            source: YlFileSource(file.path),
            format: kind == 'malformed'
                ? YlSubtitleFormat.srt
                : YlSubtitleFormat.pgs,
          ),
        ]);
        throw StateError('accepted bad subtitle');
      } on YlPlayerException catch (e) {
        final error = e.failure;
        check(
          error.code ==
              (kind == 'malformed'
                  ? YlFailureCodes.subtitleMalformed
                  : YlFailureCodes.subtitleTooLarge),
          'wrong batch failure',
        );
        check(
          error.scope == YlFailureScope.command &&
              error.diagnosticId.isNotEmpty &&
              !error.message.contains(folder.path) &&
              !error.message.contains('private marker'),
          'batch diagnostics',
        );
        check(
          player.state.subtitles.selectedTrackId == 'text' &&
              player.state.failure == null,
          'changed original track',
        );
        rejected.add({
          'code': error.code,
          'reference': error.diagnosticId,
          'scope': error.scope.name,
        });
      }
    }

    cue.onRenderFailure!();
    check(
      errors.length == 1 && player.state.subtitles.selectedTrackId == 'text',
      'stale callback',
    );
    return {
      'rejectedBatches': rejected,
      'renderer': 'PGS overlay with controlled invalid engine image bytes',
      'code': failure.code,
      'diagnosticId': failure.diagnosticId,
      'scope': failure.scope.name,
      'category': failure.category.name,
      'retryable': failure.retryable,
      'decoderCalls': calls,
      'failureEvents': errors.length,
      'framePositionBeforeMs': start,
      'positionAfterMs': player.state.timeline.position.inMilliseconds,
      'sameSession': player.state.sessionId == session.id,
      'replacementSelected': 'text',
      'staleCallbackIgnored': true,
    };
  } finally {
    await events.cancel();
    await player.dispose();
    await folder.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  for (final name in ['subtitle', 'dns']) {
    stdout.writeln('APPLE_START $name');
    await stdout.flush();
    try {
      final r = await (name == 'dns' ? dns.probe() : sub()).timeout(
        Duration(seconds: name == 'dns' ? 190 : 70),
      );
      stdout.writeln('APPLE_RESULT_$name ${jsonEncode(r)}');
    } catch (e, stack) {
      stdout.writeln(
        'APPLE_PROBE_FAILURE_$name ${e.runtimeType}: $e ${stack.toString().split("\n").take(3).join(" ")}',
      );
    }
    await stdout.flush();
  }
  exit(0);
}
