import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';
import 'package:tvs/models/live_channel.dart';
import 'package:tvs/services/native_video_playback_session.dart';
import 'package:tvs/utils/live_player_controller.dart';
import 'package:tvs/utils/video_playback_error.dart';
import 'package:tvs/utils/video_playback_policy.dart';
import 'package:yl_player/yl_player.dart';

import 'support/authenticated_hls_server.dart';

const auth = 'Bearer owned-live-marker';
const query = 'owned-query-marker';

void check(bool ok, String stage) {
  if (!ok) throw StateError(stage);
}

// The gates delay delivery to the channel controller only. The TVS session,
// native HTTP request, cancellation and public diagnostic all run normally.
class Media implements LiveMediaPlayer {
  Media(this.session);
  final NativeVideoPlaybackSession session;
  final opens = <String>[];
  final failures = <String, String>{};
  final ids = <String, String?>{};
  final oldSettled = Completer<void>();
  final deliver = Completer<void>();

  @override
  Future<void> open(String url) async {
    final path = Uri.parse(url).path;
    opens.add(path);
    try {
      await session.open(
        NativeVideoMedia(uri: url, httpHeaders: const {'Authorization': auth}),
      );
    } on Object catch (e) {
      failures[path] = safeVideoPlaybackDiagnostics(e);
      ids[path] = safeVideoPlaybackReference(e);
      rethrow;
    } finally {
      if (path == '/held.m3u8' || path == '/old.m3u8') {
        oldSettled.complete();
        await deliver.future;
      }
    }
  }

  @override
  Future<void> stop() => session.stop();
  @override
  Future<void> dispose() => session.dispose();
}

Future<Map<String, Object?>> runCase(String action) async {
  final base = ProviderContainer();
  final factory = base.read(ylPlayerControllerFactoryProvider);
  final frames = <YlFirstFrameEvent>[];
  final subscriptions = <StreamSubscription<YlPlayerEvent>>[];
  final consumer = ProviderContainer(
    overrides: [
      ylPlayerControllerFactoryProvider.overrideWithValue((options) async {
        final player = await factory(options);
        subscriptions.add(
          player.events.listen((e) {
            if (e is YlFirstFrameEvent) frames.add(e);
          }),
        );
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
  final media = Media(session);
  final live = LivePlayerController(player: media);
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final paths = <String>[];
  final receivedAuth = <bool>[];
  final held = Completer<void>();
  final disconnected = Completer<void>();
  Socket? peer;
  final healthy = action == 'late denial after recovery'
      ? await AuthenticatedHlsServer.start(sameOrigin: true)
      : null;
  String url(String name) =>
      'http://127.0.0.1:${origin.port}/$name.m3u8?token=$query';
  origin.listen((request) async {
    final path = request.uri.path;
    paths.add(path);
    receivedAuth.add(request.headers.value('Authorization') == auth);
    if (path == '/held.m3u8') {
      final socket = await request.response.detachSocket(writeHeaders: false);
      peer = socket;
      socket.listen(
        (_) {},
        onDone: () {
          if (!disconnected.isCompleted) disconnected.complete();
        },
        onError: (Object e) {
          if (!disconnected.isCompleted) disconnected.completeError(e);
        },
      );
      held.complete();
      return;
    }
    request.response.statusCode = path.startsWith('/missing') ? 404 : 403;
    await request.response.close();
  });
  try {
    if (action == 'mixed source summary') {
      final labels = [
        'denied1',
        'invalid2',
        'missing3',
        'denied4',
        'missing5',
        'denied6',
        'invalid7',
        'missing8',
        'denied9',
        'missing10',
      ];
      await live.play(
        LiveChannel(
          name: 'Owned',
          urls: [
            for (final s in labels)
              if (s.startsWith('invalid'))
                'udp://fixture.invalid/$s'
              else
                url(s),
          ],
        ),
      );
      final state = live.state;
      check(state is LivePlayerError, 'missing summary');
      final failure = state as LivePlayerError;
      final expectedPaths = [
        for (final s in labels)
          if (!s.startsWith('invalid')) '/$s.m3u8',
      ];
      check(listEquals(media.opens, expectedPaths), 'business source order');
      // Platform-default Media3 HLS retries a missing playlist three times.
      // Each 403 is terminal on its first request.
      final expectedRequests = [
        for (final path in expectedPaths)
          ...List.filled(path.startsWith('/missing') ? 4 : 1, path),
      ];
      check(
        listEquals(paths, expectedRequests),
        'HTTP request order or budget',
      );
      check(receivedAuth.every((v) => v), 'HTTP credentials');
      for (final text in [failure.message, failure.diagnostics]) {
        final order = RegExp(
          r'源 (\d+)/10',
        ).allMatches(text).map((m) => int.parse(m[1]!)).toList();
        check(
          listEquals(order, [1, 2, 3, 4, 5, 6, 7, 8]) &&
              text.contains('另有 2 次失败'),
          'bounded summary',
        );
        check(
          ![
            auth,
            query,
            '127.0.0.1',
            'fixture.invalid',
            '.m3u8',
          ].any(text.contains),
          'private summary data',
        );
      }
      final entries = failure.diagnostics.split('；');
      for (var i = 0; i < 8; i++) {
        final name = labels[i], path = '/$name.m3u8', detail = entries[i];
        if (name.startsWith('invalid')) {
          check(
            detail.contains('stage=validation') &&
                failure.message.contains('源 ${i + 1}/10（地址检查）'),
            'validation stage',
          );
        } else {
          final code = name.startsWith('missing')
              ? 'network.http_status.404'
              : 'network.http_forbidden';
          final id = media.ids[path];
          check(
            id != null &&
                detail.contains('stage=opening') &&
                detail.contains('code=$code,') &&
                detail.contains('diagnosticId=$id') &&
                failure.message.contains('参考编号：$id'),
            'source diagnostic: ${i + 1} $detail expected=$id',
          );
        }
      }
      check(
        media.ids.values.whereType<String>().toSet().length == 8 &&
            frames.isEmpty,
        'distinct native failures',
      );
      return {
        'case': action,
        'httpRequests': paths.length,
        'httpRequestsPerSource': [
          for (final path in expectedPaths)
            paths.where((p) => p == path).length,
        ],
        'reportedOrdinals': [1, 2, 3, 4, 5, 6, 7, 8],
        'omitted': 2,
        'authenticated': true,
        'nativeIdsByPath': media.ids,
      };
    }

    final delayedFailure = healthy != null;
    final previous = live.play(
      LiveChannel(
        name: 'Old',
        urls: [url(delayedFailure ? 'old' : 'held'), url('unused')],
      ),
    );
    await (delayedFailure ? media.oldSettled.future : held.future).timeout(
      const Duration(seconds: 12),
    );
    if (action == 'stop') {
      await live.stop();
    } else if (action == 'dispose') {
      await live.dispose();
    } else {
      await live.play(
        LiveChannel(
          name: 'New',
          urls: [healthy?.masterUri.toString() ?? url('missing-new')],
        ),
      );
    }
    await media.oldSettled.future.timeout(const Duration(seconds: 12));
    if (!delayedFailure) {
      await disconnected.future.timeout(const Duration(seconds: 10));
    }
    final current = live.state;
    final row = <String, Object?>{
      'case': action,
      'oldSocketDisconnected': delayedFailure ? null : true,
    };
    if (delayedFailure) {
      check(
        media.failures['/old.m3u8']?.contains('network.http_forbidden') == true,
        'old error',
      );
      final id = session.playbackSession?.id;
      check(
        current is LivePlayerPlaying &&
            id != null &&
            frames.any((e) => e.sessionId == id),
        'new first frame',
      );
      row.addAll({
        'oldDiagnosticId': media.ids['/old.m3u8'],
        'firstFrameSession': id!.value,
      });
    } else if (action == 'replace') {
      final id = media.ids['/missing-new.m3u8'];
      check(
        current is LivePlayerError &&
            id != null &&
            current.diagnostics.contains('code=network.http_status.404,') &&
            current.diagnostics.contains('diagnosticId=$id'),
        'replacement error',
      );
      row['newDiagnosticId'] = id;
    } else {
      check(current is LivePlayerIdle, 'idle state');
    }
    media.deliver.complete();
    await previous.timeout(const Duration(seconds: 12));
    check(identical(live.state, current), 'stale result changed state');
    check(
      listEquals(
            paths,
            delayedFailure
                ? ['/old.m3u8']
                : action == 'replace'
                ? ['/held.m3u8', ...List.filled(4, '/missing-new.m3u8')]
                : ['/held.m3u8'],
          ) &&
          receivedAuth.every((v) => v),
      'unexpected old fallback',
    );
    return {...row, 'requests': paths, 'statePreserved': true};
  } finally {
    if (!media.deliver.isCompleted) media.deliver.complete();
    peer?.destroy();
    await live.dispose();
    for (final s in subscriptions) {
      await s.cancel();
    }
    consumer.dispose();
    base.dispose();
    await origin.close(force: true);
    await healthy?.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  var stage = 'Release mode';
  try {
    check(kReleaseMode, stage);
    for (final action in [
      'mixed source summary',
      'replace',
      'stop',
      'dispose',
      'late denial after recovery',
    ]) {
      stage = action;
      final result = await runCase(action).timeout(const Duration(seconds: 75));
      print('YL_LIVE_ROW=${jsonEncode(result)}');
    }
    print('YL_LIVE_END=passed');
  } on Object catch (e) {
    print(
      'YL_LIVE_END=failed $stage ${e is StateError ? e.message : e.runtimeType}',
    );
  }
}
