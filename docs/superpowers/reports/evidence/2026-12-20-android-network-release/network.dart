import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';
import 'package:tvs/models/live_channel.dart';
import 'package:tvs/services/native_video_playback_session.dart';
import 'package:tvs/utils/live_player_controller.dart';
import 'package:tvs/utils/video_playback_policy.dart';
import 'package:yl_player/yl_player.dart';

import 'consumer.dart' as forbidden;
import 'live_errors.dart' as errors;
import 'support/authenticated_hls_server.dart';

const host = 'yl-net-review.invalid';

Future<void> network() async {
  try {
    await InternetAddress.lookup(host).timeout(const Duration(seconds: 10));
    throw StateError('negative lookup required');
  } on SocketException {
    print('YL_NET_DNS=negative');
  }
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final good = await AuthenticatedHlsServer.start(sameOrigin: true);
  final calls = <String, int>{};
  final manifest = await rootBundle.loadString(
    'assets/test_media/dash/manifest.mpd',
  );
  origin.listen((r) async {
    final path = r.uri.path;
    calls.update(path, (n) => n + 1, ifAbsent: () => 1);
    final response = r.response;
    if (path == '/redirect.m3u8') {
      await response.redirect(Uri.https(host, '/child.m3u8'));
      return;
    } else if (path == '/child.m3u8') {
      response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
      );
      response.write(
        '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nhttps://$host/child.ts\n#EXT-X-ENDLIST\n',
      );
    } else if (path == '/segment.mpd') {
      response.headers.contentType = ContentType('application', 'dash+xml');
      response.write(
        manifest.replaceAll('<BaseURL>period', '<BaseURL>https://$host/period'),
      );
    } else {
      response.statusCode = 403;
    }
    await response.close();
  });
  final base = ProviderContainer();
  final create = base.read(ylPlayerControllerFactoryProvider);
  final consumer = ProviderContainer(
    overrides: [
      ylPlayerControllerFactoryProvider.overrideWithValue((options) async {
        final player = await create(options);
        runApp(
          Directionality(
            textDirection: TextDirection.ltr,
            child: YlPlayerView(key: ObjectKey(player), controller: player),
          ),
        );
        await WidgetsBinding.instance.endOfFrame;
        return player;
      }),
    ],
  );
  final session = consumer.read(nativeVideoPlaybackSessionFactoryProvider)(
    resolveNativeVideoProfiles(kind: VideoPlaybackKind.live),
  );
  final media = errors.Media(session);
  final live = LivePlayerController(player: media);
  String url(String path) => 'http://127.0.0.1:${origin.port}$path';
  Future<void> play(List<String> urls) => live
      .play(LiveChannel(name: 'Review', urls: urls))
      .timeout(const Duration(seconds: 65));
  try {
    for (final path in [
      '/direct.m3u8',
      '/direct.mpd',
      '/redirect.m3u8',
      '/child.m3u8',
      '/segment.mpd',
      '/denied.m3u8',
    ]) {
      final remote = path.startsWith('/direct');
      final code = path == '/denied.m3u8'
          ? 'network.http_forbidden'
          : 'network.dns_failed';
      await play([remote ? 'https://$host$path' : url(path)]);
      final result = live.state as LivePlayerError;
      final id = media.ids[path];
      final count = calls[path] ?? 0;
      final diagnostic = result.diagnostics;
      final safe =
          result.message.contains(
            code == 'network.dns_failed' ? '无法解析播放服务器地址' : 'HTTP 403',
          ) &&
          id != null &&
          id.isNotEmpty &&
          result.message.contains(id) &&
          diagnostic.contains('diagnosticId=$id') &&
          ![
            host,
            path,
            '127.0.0.1',
          ].any((m) => (result.message + diagnostic).contains(m));
      print(
        'YL_NET_ROW=${jsonEncode({'case': path, 'code': RegExp(r"code=([a-z0-9_.]+)").firstMatch(diagnostic)?[1], 'correlated': safe, 'requests': count})}',
      );
      errors.check(
        safe && diagnostic.contains('code=$code,'),
        'classification $path',
      );
      errors.check(
        remote
            ? count == 0
            : count >= 1 && count <= (code == 'network.http_forbidden' ? 1 : 4),
        'budget $path',
      );
    }
    final start = media.opens.length;
    await play(['udp://fixture.invalid/one', 'rtsp://fixture.invalid/two']);
    final skipped = live.state as LivePlayerError;
    errors.check(
      media.opens.length == start &&
          skipped.diagnostics.contains('1/2') &&
          skipped.diagnostics.contains('2/2'),
      'skipped routes',
    );
    print('YL_NET_SKIPS=2');
    await play(['https://$host/fail.m3u8', good.masterUri.toString()]);
    errors.check(
      media.opens.length == start + 2 &&
          media.failures['/fail.m3u8']!.contains('network.dns_failed') &&
          live.state is LivePlayerPlaying,
      'fallback',
    );
    await session.playbackSession!.firstFrame.timeout(
      const Duration(seconds: 15),
    );
    await live.stop();
    errors.check(live.state is LivePlayerIdle, 'idle');
    print('YL_NET_RECOVER=frame-and-idle');
  } finally {
    await live.dispose();
    consumer.dispose();
    base.dispose();
    await origin.close(force: true);
    await good.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  if (!kReleaseMode) throw StateError('release required');
  await forbidden.main();
  await errors.main();
  try {
    await network();
    print('YL_NET_END=passed');
  } catch (e) {
    print('YL_NET_END=failed ${e is StateError ? e.message : e.runtimeType}');
  }
}
