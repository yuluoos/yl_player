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
void require(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final player = await YlPlayerController.create(
    options: const YlPlayerOptions(
      audioPolicy: YlAudioPolicy.appManaged,
      decoderPolicy: YlDecoderPolicy.hardwareRequired,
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
    final files = <File>[];
    for (final label in ['1280x720', '1920x1080-30']) {
      final data = await rootBundle.load(
        'assets/test_media/format_matrix/av1-$label.mkv',
      );
      files.add(
        await File(
          '${dir.path}/$label.mkv',
        ).writeAsBytes(Uint8List.sublistView(data)),
      );
    }
    await Future<void>.delayed(const Duration(seconds: 3));
    record({
      'case': 'av1',
      'policy': 'hardwareRequired',
      'baseline': await stats(),
    });
    final ids = <Object>{};
    for (final file in files) {
      final session = await player.load(
        YlFileSource(file.path, format: YlMediaFormat.matroska),
      );
      require(ids.add(session.id), 'stale');
      await session.ready.timeout(const Duration(seconds: 10));
      await session.play();
      await session.firstFrame.timeout(const Duration(seconds: 10));
      final clock = Stopwatch()..start();
      final last = file == files.last;
      var index = 0;
      var ended = false;
      final decoder = player.state.decoderIdentity;
      while (clock.elapsed.inSeconds < 20) {
        final state = player.state;
        if (state.failure != null) throw YlPlayerException(state.failure!);
        final pos = state.timeline.position.inMilliseconds;
        require(
          state.sessionId == session.id &&
              decoder != null &&
              decoder.isNotEmpty &&
              state.decoderIdentity == decoder &&
              state.decoderMode.name == 'hardware' &&
              state.audioTracks.any((t) => t.isSelected),
          'hardware evidence',
        );
        if (pos >= index * 1000 + 350 && index < 12) {
          final rgb = await channel.invokeMethod<int>('pixel', false);
          record({
            'input': file.uri.pathSegments.last,
            'session': session.id.value,
            'marker': index,
            'rgb': rgb,
            'pos': pos,
            'decoder': decoder,
            'mode': state.decoderMode.name,
            ...await stats(),
          });
          final ref = [0xff1800, 0x00d700, 0x000fff, 0xffffff][index % 4];
          require(
            rgb != null &&
                [0, 8, 16].every(
                  (s) => (((rgb >> s) & 255) - ((ref >> s) & 255)).abs() <= 24,
                ),
            'pixel',
          );
          index++;
          if (index == 4) {
            if (!last) break;
            await session.seekTo(const Duration(milliseconds: 6100));
            index = 6;
          }
        }
        if (state.status == YlPlaybackStatus.completed) {
          ended = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      require(last ? ended && index == 12 : !ended && index == 4, 'timeline');
      record({'completed': ended, 'elapsedMs': clock.elapsedMilliseconds});
    }
    passed = true;
  } on YlPlayerException catch (e) {
    record({
      'code': e.failure.code,
      'scope': e.failure.scope.name,
      'retryable': e.failure.retryable,
    });
  } on StateError catch (e) {
    record({'reason': e.message});
  } on Object catch (e) {
    record({'type': e.runtimeType.toString()});
  } finally {
    await player.dispose();
    await dir.delete(recursive: true);
    record({'passed': passed});
  }
}
