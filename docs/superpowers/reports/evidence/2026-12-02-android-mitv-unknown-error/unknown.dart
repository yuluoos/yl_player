import 'dart:async';
import 'dart:convert';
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

void check(bool value, String label) {
  if (!value) throw StateError(label);
}

class Media implements LiveMediaPlayer {
  Media(this.session);
  final NativeVideoPlaybackSession session;
  final errors = <Object>[];
  int opens = 0;

  @override
  Future<void> open(String url) async {
    opens++;
    try {
      if (Uri.parse(url).queryParameters['err12'] == 'dart') {
        throw StateError('owned-private-dart-marker');
      }
      await session.open(NativeVideoMedia(uri: url));
    } on Object catch (error) {
      errors.add(error);
      rethrow;
    }
  }

  @override
  Future<void> stop() => session.stop();
  @override
  Future<void> dispose() => session.dispose();
}

void emit(String kind, Map<String, Object?> data) {
  print('YL_UNKNOWN_$kind=${jsonEncode(data)}');
}

Future<void> runCase(String scenario) async {
  final server = await AuthenticatedHlsServer.start(
    sameOrigin: true,
    isLive: true,
  );
  final base = ProviderContainer();
  final factory = base.read(ylPlayerControllerFactoryProvider);
  final subscriptions = <StreamSubscription<YlPlayerEvent>>[];
  final frames = <YlPlaybackSessionId>[];
  final runtimeError = Completer<YlPlaybackFailedEvent>();
  final consumer = ProviderContainer(
    overrides: [
      ylPlayerControllerFactoryProvider.overrideWithValue((options) async {
        final player = await factory(options);
        subscriptions.add(
          player.events.listen((event) {
            if (event is YlFirstFrameEvent) frames.add(event.sessionId);
            if (event is YlPlaybackFailedEvent && !runtimeError.isCompleted)
              runtimeError.complete(event);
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
  final url = server.masterUri
      .replace(
        queryParameters: {
          'err12': scenario,
          'token': 'owned-private-query-marker',
        },
      )
      .toString();
  final channel = LiveChannel(name: 'Owned', urls: [url]);
  final failures = <Object>[];
  try {
    await live.play(channel);
    if (scenario == 'playback') {
      final id = session.playbackSession?.id;
      check(
        live.state is LivePlayerPlaying && id != null && frames.contains(id),
        'missing first frame',
      );
      await session.setSpeed(1.25);
      final event = await runtimeError.future.timeout(
        const Duration(seconds: 10),
      );
      check(
        event.sessionId == id &&
            session.controller?.state.failure == event.failure,
        'wrong failure session',
      );
      failures.add(event.failure);
      await live.fail('直播播放失败', error: event.failure);
    }
    failures.addAll(media.errors);
    final state = live.state as LivePlayerError;
    final stages = scenario == 'playback'
        ? ['playback', 'reconnecting', 'reconnecting']
        : ['opening'];
    final labels = scenario == 'playback' ? ['播放中断', '重新连接', '重新连接'] : ['启动播放'];
    final diagnostics = state.diagnostics.split('；');
    final message = state.message.split('；');
    check(
      media.opens == stages.length &&
          failures.length == stages.length &&
          diagnostics.length == stages.length &&
          message.length == stages.length,
      'wrong number of attempts',
    );
    check(
      ![
        'owned-private-',
        '127.0.0.1',
        'master.m3u8',
        'IllegalStateException',
        'StateError',
      ].any(
        (value) =>
            state.message.contains(value) || state.diagnostics.contains(value),
      ),
      'private data in consumer state',
    );
    for (var i = 0; i < stages.length; i++) {
      final reference = safeVideoPlaybackReference(failures[i]);
      final stage = stages[i];
      final detail = diagnostics[i];
      check(
        message[i].contains('源 1/1（${labels[i]}）') &&
            detail.contains('stage=$stage,'),
        'wrong failure stage',
      );
      if (scenario == 'dart') {
        // Record the actual consumer result against the full ERR-12 criterion.
        final shown = RegExp(
          r'参考编号：([A-Za-z0-9._-]+)',
        ).firstMatch(message[i])?.group(1);
        final recorded = RegExp(
          r'diagnosticId=([A-Za-z0-9._-]+)',
        ).firstMatch(detail)?.group(1);
        emit('ROW', {
          'scenario': scenario,
          'stage': stage,
          'diagnostics': detail,
          'message': message[i],
          'upstreamReference': reference,
          'displayReference': shown,
          'referenceMatchesDiagnostics': shown != null && shown == recorded,
          'outcome': shown != null && shown == recorded
              ? 'passed'
              : 'missing_reference',
        });
      } else {
        final code = stage == 'playback'
            ? 'platform.failure'
            : 'internal.failure';
        final scope = stage == 'playback' ? 'session' : 'command';
        check(
          reference != null &&
              detail.contains('code=$code,') &&
              detail.contains('scope=$scope,') &&
              detail.contains('diagnosticId=$reference') &&
              message[i].contains('参考编号：$reference'),
          'native reference mismatch',
        );
        emit('ROW', {
          'scenario': scenario,
          'stage': stage,
          'code': code,
          'scope': scope,
          'reference': reference,
          'diagnostics': detail,
          'message': message[i],
          'outcome': 'passed',
        });
      }
    }
    if (scenario == 'playback')
      check(
        server.requestsFor('/master.m3u8').isNotEmpty,
        'missing loopback playback',
      );
  } finally {
    await live.dispose();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    consumer.dispose();
    base.dispose();
    await server.close();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  var scenario = 'release';
  try {
    check(kReleaseMode, 'Release mode required');
    for (scenario in ['opening', 'playback', 'dart']) {
      await runCase(scenario).timeout(const Duration(seconds: 50));
    }
    print('YL_UNKNOWN_END=completed');
  } on Object catch (e) {
    print(
      'YL_UNKNOWN_END=failed $scenario ${e is StateError ? e.message : e.runtimeType}',
    );
  }
}
