import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:tvs/utils/video_playback_error.dart';
import 'package:yl_player/yl_player.dart';

void check(bool ok, String step) {
  if (!ok) throw StateError(step);
}

Future<int> control(String op) async {
  final c = HttpClient();
  try {
    final request = await c.getUrl(Uri.parse('http://127.0.0.1:19352/$op'));
    final response = await request.close().timeout(const Duration(seconds: 5));
    final data = jsonDecode(await utf8.decoder.bind(response).join());
    check(response.statusCode == 200 && data['errors'].isEmpty, 'peer');
    return data['accepted'] as int;
  } finally {
    c.close(force: true);
  }
}

void record(YlFailure f, String code, String expected) {
  final text = safeVideoPlaybackError(f).message;
  final diagnostic = safeVideoPlaybackDiagnostics(f);
  final id = safeVideoPlaybackReference(f);
  check(
    f.code == code &&
        text.contains(expected) &&
        id != null &&
        id.isNotEmpty &&
        id == f.diagnosticId &&
        diagnostic.contains(id) &&
        diagnostic.contains(code),
    'diagnostic',
  );
  for (final marker in [
    '127.0.0.1',
    'live/owned',
    'private-marker',
    'rtmp://',
  ]) {
    check(!(text + diagnostic + f.message).contains(marker), 'redaction');
  }
  print(
    'YL_RTMP_ROW=${jsonEncode({'code': code, 'guidance': text, 'id': id})}',
  );
}

Future<void> exercise() async {
  final player = await YlPlayerController.create();
  final retries = <YlRetryScheduledEvent>[];
  final sub = player.events.listen((e) {
    if (e is YlRetryScheduledEvent) retries.add(e);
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
    Future<void> until(bool Function() ready) async {
      final watch = Stopwatch()..start();
      while (!ready()) {
        check(watch.elapsed.inSeconds < 24, 'state deadline');
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
    }

    YlNetworkSource source(String path) =>
        YlNetworkSource(Uri.parse('rtmp://127.0.0.1:19351/live/$path'));
    Future<void> handshake() async {
      try {
        await player.load(source('private-marker'));
        throw StateError('unexpected admission');
      } on YlPlayerException catch (e) {
        record(
          e.failure,
          YlFailureCodes.networkRtmpHandshakeFailed,
          'RTMP 连接建立失败',
        );
      }
    }

    final before = await control('silent');
    final denied = handshake();
    for (int n = 0; n < 100 && await control('stats') == before; n++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    check(await control('drop') == before + 1, 'handshake count');
    await denied;
    check(player.state.sessionId == null, 'admission');
    await control('normal');
    Future<YlPlaybackSession> open() async {
      final s = await player.load(source('owned'));
      await s.ready;
      await s.play();
      await s.firstFrame;
      check(player.state.sessionId == s.id, 'first frame');
      return s;
    }

    final session = await open();
    for (var i = 1; i <= 3; i++) {
      await control('drop');
      await until(
        () =>
            player.state.metrics.reconnectCount == i &&
            player.state.status == YlPlaybackStatus.playing &&
            player.state.sessionId == session.id &&
            player.state.timeline.position.inMilliseconds > 1000,
      );
      check(await control('stats') == before + 2 + i, 'retry count');
    }
    await control('drop');
    await until(() => player.state.status == YlPlaybackStatus.failed);
    record(
      player.state.failure!,
      YlFailureCodes.networkRtmpDisconnected,
      'RTMP 直播连接已断开',
    );
    check(
      retries.map((e) => e.delay.inMilliseconds).join(',') == '500,1000,2000' &&
          retries.every(
            (e) => e.sessionId == session.id && e.failure.retryable,
          ),
      'retry policy',
    );
    await Future<void>.delayed(const Duration(seconds: 13));
    check(await control('stats') == before + 5, 'fourth automatic attempt');
    await player.stop();
    final fresh = await open();
    check(
      fresh.id != session.id && await control('stats') == before + 6,
      'explicit reopen',
    );
    await player.stop();
  } finally {
    await sub.cancel();
    await player.dispose();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    check(kReleaseMode, 'release');
    await exercise().timeout(const Duration(seconds: 150));
    print('YL_RTMP_END=passed');
  } catch (e) {
    print('YL_RTMP_END=failed ${e is StateError ? e.message : e.runtimeType}');
  }
}
