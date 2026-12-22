// Standalone Release probe for the admitted Android AV1 profile. The host
// must verify CLK_TCK, firmware, codec module and thermal status before use.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:yl_player/yl_player.dart';

const _timeout = Duration(seconds: 12);

void _require(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

int _cpuTicks() {
  final stat = File('/proc/self/stat').readAsStringSync();
  // A process name may contain spaces. Start at field 3 after the final ')'.
  final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
  return int.parse(fields[11]) + int.parse(fields[12]);
}

// One bounded worker in the test process. Leave the UI and decoder threads
// responsive. Do not alter the production monitor, limits or clock.
int _work() {
  final clock = Stopwatch()..start();
  var value = 1;
  while (clock.elapsedMilliseconds < 3250) {
    for (var i = 0; i < 10000; i++) {
      value = (value * 31 + i) & 0x7fffffff;
    }
  }
  return value;
}

Future<File> _asset(Directory directory, String name) async {
  final data = await rootBundle.load('assets/test_media/format_matrix/$name');
  return File('${directory.path}/$name').writeAsBytes(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
}

Future<void> _run(Map<String, Object?> receipt) async {
  final tmp = await Directory.systemTemp.createTemp('yl_budget_');
  try {
    final av1 = await _asset(tmp, 'mkv-av1-opus.mkv');
    final avc = await _asset(tmp, 'mkv-avc-aac.mkv');
    final player = await YlPlayerController.create(
      options: const YlPlayerOptions(audioPolicy: YlAudioPolicy.appManaged),
    ).timeout(_timeout);
    final failures = <YlPlaybackFailedEvent>[];
    final subscription = player.events.listen((event) {
      if (event is YlPlaybackFailedEvent) failures.add(event);
    });
    try {
      await player.setVolume(0);
      runApp(
        Directionality(
          textDirection: TextDirection.ltr,
          child: YlPlayerView(controller: player),
        ),
      );
      await WidgetsBinding.instance.endOfFrame;
      Future<YlPlaybackSession> start(File asset, YlLoadOptions options) async {
        final session = await player
            .load(YlFileSource(asset.path), options: options)
            .timeout(_timeout);
        await session.ready.timeout(_timeout);
        await session.play().timeout(_timeout);
        await session.firstFrame.timeout(_timeout);
        return session;
      }

      final watch = Stopwatch()..start();
      final before = _cpuTicks();
      final original = await start(av1, const YlLoadOptions());
      final initial = player.state;
      receipt['decoder'] = initial.decoderIdentity;
      receipt['mode'] = initial.decoderMode.name;
      _require(
        initial.decoderMode == YlDecoderMode.software &&
            initial.decoderIdentity == 'c2.android.av1-dav1d.decoder',
        'AV1 not admitted',
      );
      _require(
        initial.failure == null && player.isCurrentFramePresented,
        'missing AV1 output',
      );
      receipt['firstFrameMs'] = watch.elapsedMilliseconds;
      final work = Isolate.run(_work);
      final failed = await player.states
          .firstWhere((s) => s.failure != null)
          .timeout(_timeout);
      final ticks = _cpuTicks() - before;
      final elapsedMs = watch.elapsedMilliseconds;
      receipt['elapsedMs'] = elapsedMs;
      receipt['cpuTicks'] = ticks;
      await work;
      final failure = failed.failure!;
      receipt['code'] = failure.code;
      receipt['scope'] = failure.scope.name;
      receipt['retryable'] = failure.retryable;
      _require(
        failed.sessionId == original.id &&
            failure.code == YlFailureCodes.resourceExhausted &&
            failure.category == YlFailureCategory.resource &&
            failure.scope == YlFailureScope.session &&
            !failure.retryable,
        'wrong exhaustion failure',
      );
      _require(
        failure.diagnosticId.isNotEmpty &&
            !failure.message.contains(av1.path) &&
            !failure.diagnosticId.contains(av1.path),
        'unsafe diagnostics',
      );
      _require(ticks > 300 && elapsedMs < 5000, 'CPU window not proven');
      final fresh = await start(
        avc,
        const YlLoadOptions(
          decoderPolicyOverride: YlDecoderPolicy.hardwareRequired,
        ),
      );
      _require(fresh.id != original.id, 'stale session');
      await fresh.seekTo(const Duration(seconds: 1)).timeout(_timeout);
      final resumed = await player.states
          .firstWhere(
            (s) =>
                s.sessionId == fresh.id &&
                s.status == YlPlaybackStatus.playing &&
                s.timeline.position.inMilliseconds > 1500,
          )
          .timeout(_timeout);
      receipt['recoveredMs'] = resumed.timeline.position.inMilliseconds;
      receipt['recoveredDecoder'] = resumed.decoderIdentity;
      receipt['errors'] = failures.length;
      _require(
        resumed.failure == null &&
            resumed.decoderMode == YlDecoderMode.hardware &&
            player.isCurrentFramePresented,
        'missing AVC hardware recovery',
      );
      _require(
        failures.length == 1 &&
            failures.single.sessionId == original.id &&
            failures.single.failure.diagnosticId == failure.diagnosticId,
        'wrong failure events',
      );
      await player.stop().timeout(_timeout);
      _require(player.state.sessionId == null, 'stop failed');
    } finally {
      await subscription.cancel();
      await player.dispose().timeout(_timeout);
    }
  } finally {
    await tmp.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final receipt = <String, Object?>{};
  try {
    _require(
      Platform.isAndroid &&
          kReleaseMode &&
          const int.fromEnvironment('YL_ANDROID_CLK_TCK') == 100,
      'requires Android Release with CLK_TCK=100',
    );
    await _run(receipt);
    receipt['passed'] = true;
  } catch (error) {
    receipt['passed'] = false;
    receipt['error'] = error is StateError
        ? error.message
        : error.runtimeType.toString();
  }
  debugPrintSynchronously('YL_ANDROID_BUDGET ${jsonEncode(receipt)}');
}
