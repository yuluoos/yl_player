import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

const channel = MethodChannel('yl/decoder-profiles');
void record(Map<String, Object?> v) =>
    debugPrintSynchronously('YL_PIXEL=${jsonEncode(v)}');
Future<Map<String, dynamic>> stats() async =>
    (await channel.invokeMapMethod<String, dynamic>('thermal'))!;
void require(bool test, String reason) {
  if (!test) throw StateError(reason);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final name = (await channel.invokeMethod<String>('case'))!;
  final policy = switch (name) {
    'strict' || 'absent' || 'broken' => YlDecoderPolicy.hardwareRequired,
    'public' => YlDecoderPolicy.systemDefault,
    _ => YlDecoderPolicy.hardwarePreferred,
  };
  final soft = name == 'soak' || name == 'fallback';
  final expected = switch (name) {
    'absent' || 'broken' || 'unlisted' => YlFailureCodes.decoderUnavailable,
    'hot' || 'packet' => YlFailureCodes.resourceExhausted,
    _ => null,
  };
  final player = await YlPlayerController.create(
    options: YlPlayerOptions(
      audioPolicy: YlAudioPolicy.appManaged,
      decoderPolicy: policy,
    ),
  );
  runApp(
    Directionality(
      textDirection: TextDirection.ltr,
      child: YlPlayerView(controller: player),
    ),
  );
  final dir = await Directory.systemTemp.createTemp();
  var passed = false;
  try {
    await player.setVolume(0);
    final data = await rootBundle.load(
      'assets/test_media/format_matrix/ps-avc-mp3.mpg',
    );
    final file = await File(
      '${dir.path}/$name.mpg',
    ).writeAsBytes(Uint8List.sublistView(data));
    await Future<void>.delayed(const Duration(seconds: 3));
    final base = await stats();
    record({'case': name, 'policy': policy.name, 'baseline': base});
    if (name == 'hot') require(base['thermal'] > 0, 'no thermal pressure');
    if (soft || name == 'packet') require(base['thermal'] == 0, 'non-nominal');
    final session = await player.load(
      YlFileSource(file.path, format: YlMediaFormat.mpegPs),
    );
    await session.ready.timeout(const Duration(seconds: 10));
    await session.play();
    await session.firstFrame.timeout(const Duration(seconds: 10));
    final clock = Stopwatch()..start();
    var seeks = 0, marker = 0, next = 0;
    final soak = name == 'soak';
    final decoder = player.state.decoderIdentity;
    while (clock.elapsed.inSeconds < (soak ? 600 : 12)) {
      final state = player.state;
      if (state.failure != null) throw YlPlayerException(state.failure!);
      final pos = state.timeline.position.inMilliseconds;
      require(
        state.sessionId == session.id &&
            state.decoderIdentity == decoder &&
            decoder != null &&
            decoder.isNotEmpty &&
            state.decoderMode.name == (soft ? 'software' : 'hardware') &&
            (!soft || decoder == 'ffmpeg-h264') &&
            state.audioTracks.any((t) => t.isSelected),
        'decoder',
      );
      if (clock.elapsedMilliseconds >= next) {
        final sample = await stats();
        record({
          'ms': clock.elapsedMilliseconds,
          'pos': pos,
          'seeks': seeks,
          'decoder': decoder,
          'mode': state.decoderMode.name,
          ...sample,
        });
        if (soft) require(sample['thermal'] == 0, 'thermal');
        next += 5000;
      }
      if (marker < 4 && pos >= marker * 1000 + 350) {
        final rgb = await channel.invokeMethod<int>('pixel', false);
        record({'pos': pos, 'rgb': rgb, 'marker': marker, 'seeks': seeks});
        final ref = [0xff0000, 0x00ff00, 0x0000ff, 0xffffff][marker];
        require(
          rgb != null &&
              [0, 8, 16].every(
                (s) => (((rgb >> s) & 255) - ((ref >> s) & 255)).abs() <= 24,
              ),
          'pixel',
        );
        marker++;
      }
      if (state.status == YlPlaybackStatus.completed) {
        require(marker == 4 && expected == null, 'completion');
        if (!soak) {
          passed = true;
          break;
        }
        await session.seekTo(const Duration(milliseconds: 200));
        await session.play();
        seeks++;
        marker = 1;
      }
      await Future<void>.delayed(const Duration(milliseconds: 85));
    }
    final end = await stats();
    record({'endMs': clock.elapsedMilliseconds, 'seeks': seeks, ...end});
    if (soak) passed = seeks >= 140 && end['thermal'] == 0;
  } on YlPlayerException catch (e) {
    final f = e.failure;
    record({
      'code': f.code,
      'scope': f.scope.name,
      'retryable': f.retryable,
      'identified': f.diagnosticId.isNotEmpty,
      ...await stats(),
    });
    passed = expected == f.code && !f.retryable && f.diagnosticId.isNotEmpty;
  } on StateError catch (e) {
    record({'reason': e.message, 'failure': player.state.failure?.code});
  } on Object catch (e) {
    record({
      'type': e.runtimeType.toString(),
      'failure': player.state.failure?.code,
    });
  } finally {
    await player.dispose();
    await dir.delete(recursive: true);
    record({'passed': passed});
  }
}
