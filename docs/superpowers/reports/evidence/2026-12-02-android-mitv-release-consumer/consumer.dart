import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:riverpod/riverpod.dart';
import 'package:tvs/models/live_channel.dart';
import 'package:tvs/services/native_video_playback_session.dart';
import 'package:tvs/utils/live_player_controller.dart';
import 'package:tvs/utils/video_playback_error.dart';
import 'package:tvs/utils/video_playback_policy.dart';
import 'package:yl_player/yl_player.dart';

import 'support/authenticated_hls_server.dart';
import 'support/dash_server.dart';

const _auth = 'Bearer err03-owned-test-marker';
const _query = 'err03-private-query';

void check(bool condition, String stage) {
  if (!condition) throw StateError(stage);
}

class _Media implements LiveMediaPlayer {
  _Media(this.session);
  final NativeVideoPlaybackSession session;
  String? failureId;

  @override
  Future<void> open(String url) async {
    try {
      await session.open(
        NativeVideoMedia(uri: url, httpHeaders: const {'Authorization': _auth}),
      );
    } catch (error) {
      failureId = safeVideoPlaybackReference(error);
      rethrow;
    }
  }

  @override
  Future<void> stop() => session.stop();

  @override
  Future<void> dispose() => session.dispose();
}

Future<void> runCase(String protocol, String path) async {
  final hls = protocol == 'HLS'
      ? await AuthenticatedHlsServer.start(
          sameOrigin: true,
          forbiddenPath: path,
        )
      : null;
  final dash = hls == null
      ? await DashServer.start(
          segmentBaseVersion: path.endsWith('.mp4') ? 0 : null,
          responseStatusByPrefix: {path: 403},
        )
      : null;
  final uri = (hls?.masterUri ?? dash!.automaticUri).replace(
    queryParameters: {'token': _query},
  );
  final channel = LiveChannel(name: 'ERR-03', urls: [uri.toString()]);
  final production = ProviderContainer();
  final create = production.read(ylPlayerControllerFactoryProvider);
  final frames = <YlFirstFrameEvent>[];
  final subscriptions = <StreamSubscription<YlPlayerEvent>>[];
  final consumer = ProviderContainer(
    overrides: [
      ylPlayerControllerFactoryProvider.overrideWithValue((options) async {
        final player = await create(options);
        subscriptions.add(
          player.events.listen((event) {
            if (event is YlFirstFrameEvent) frames.add(event);
          }),
        );
        runApp(
          MaterialApp(
            home: YlPlayerView(key: ObjectKey(player), controller: player),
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
  final media = _Media(session);
  final live = LivePlayerController(player: media);
  try {
    await live.play(channel);
    final denied = live.state;
    check(denied is LivePlayerError, 'missing TVS error');
    final error = denied as LivePlayerError;
    final id = media.failureId;
    check(id != null && id.isNotEmpty, 'missing native diagnostic');
    check(
      error.message.contains('HTTP 403') &&
          error.message.contains('检查源权限') &&
          error.message.contains('参考编号：$id'),
      'consumer guidance',
    );
    check(
      error.diagnostics.contains('code=network.http_forbidden') &&
          error.diagnostics.contains('retryable=false') &&
          error.diagnostics.contains('diagnosticId=$id'),
      'consumer diagnostic',
    );
    for (final marker in [_auth, _query, uri.host, path]) {
      check(
        !('${error.message} ${error.diagnostics}').contains(marker),
        'diagnostic disclosure',
      );
    }
    check(frames.isEmpty, 'frame presented during denial');
    final headers = hls != null
        ? hls.requestsFor(path).map((r) => r.header('authorization')).toList()
        : dash!
              .requestsFor(path)
              .map((r) => r.header('authorization'))
              .toList();
    check(
      headers.length == 1 && headers.single == _auth,
      'authenticated request budget',
    );
    final range = dash?.requestsFor(path).single.header('range');
    if (path.endsWith('.mp4')) {
      check(
        ['bytes=826-905', 'bytes=0-905'].contains(range),
        'denied index range',
      );
    }
    hls?.forbiddenPath = null;
    dash?.responseStatusByPrefix.remove(path);
    await live.play(channel);
    final current = session.playbackSession;
    check(
      live.state is LivePlayerPlaying && current != null,
      'consumer recovery',
    );
    await current!.firstFrame.timeout(const Duration(seconds: 10));
    check(
      frames.any((e) => e.sessionId == current.id),
      'missing matching recovery frame',
    );
    final count =
        hls?.requestsFor(path).length ?? dash!.requestsFor(path).length;
    check(count > 1, 'missing recovery request');
    if (path.endsWith('.mp4')) {
      check(
        dash!.requestsFor(path).skip(1).any((r) => r.header('range') == range),
        'index recovery range',
      );
    }
    await live.stop();
    check(live.state is LivePlayerIdle, 'stop did not reach idle');
    print(
      'YL_ERR03_ROW=${jsonEncode({'protocol': protocol, 'path': path, 'deniedRequests': headers.length, 'authenticated': true, 'diagnosticId': id, 'message': error.message, 'diagnostics': error.diagnostics, 'range': range, 'recoverySession': current.id.value, 'matchingFirstFrame': true, 'requestsAfterRecovery': count, 'idle': true})}',
    );
  } finally {
    await live.dispose();
    for (final sub in subscriptions) {
      await sub.cancel();
    }
    consumer.dispose();
    production.dispose();
    await hls?.close();
    await dash?.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  var stage = 'release mode';
  try {
    check(kReleaseMode, stage);
    for (final (protocol, paths) in [
      ('HLS', ['/master.m3u8', '/media.m3u8', '/key.bin', '/segment0.ts']),
      (
        'DASH',
        [
          '/manifest.mpd',
          '/period0/indexed-0.mp4',
          '/period0/init-0.m4s',
          '/period0/chunk-0-00001.m4s',
        ],
      ),
    ]) {
      for (final path in paths) {
        stage = '$protocol $path';
        await runCase(protocol, path).timeout(const Duration(seconds: 75));
      }
    }
    print('YL_ERR03_END=passed');
  } catch (error) {
    print(
      'YL_ERR03_END=failed $stage ${error is StateError ? error.message : error.runtimeType}',
    );
  }
}
